import Foundation
import UIKit
import simd

struct WallArtReportData {
    let space: GallerySpace?
    let artworks: [DetectedArtwork]
    let artImages: [UUID: UIImage]
    let gaps: [ArtworkGapMeasurement]
    let unit: ArtMeasurementUnit
    let hardware: ArtHangingHardware
    let nailDropMeters: Float
    let floorY: Float?
}

enum WallArtHangingReportGenerator {
    private static let pageRect = CGRect(x: 0, y: 0, width: 612, height: 792) // US Letter 72 dpi
    private static let margin: CGFloat = 38
    private static let inkColor = UIColor(red: 0.11, green: 0.11, blue: 0.10, alpha: 1.0)
    private static let mutedInk = UIColor(red: 0.42, green: 0.41, blue: 0.39, alpha: 1.0)
    private static let accentColor = UIColor(red: 0.722, green: 0.365, blue: 0.231, alpha: 1.0)
    private static let wallFill = UIColor(red: 0.96, green: 0.95, blue: 0.93, alpha: 1.0)
    private static let hairline = UIColor(white: 0.84, alpha: 1.0)

    static func generateWallReportPDF(_ data: WallArtReportData) -> Data {
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [
            kCGPDFContextTitle as String: "Wallwright Hanging & Nail Report",
            kCGPDFContextCreator as String: "Wallwright"
        ]
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect, format: format)

        return renderer.pdfData { ctx in
            // Page 1: Live Wall Elevation & Nail Schedule (when wall artworks exist)
            if !data.artworks.isEmpty || data.space == nil {
                ctx.beginPage()
                drawWallCapturePage(in: ctx.cgContext, data: data)
            }

            // Append 3D Room Layout + Per-Wall Elevations if a 3D space has been modeled
            if let space = data.space {
                drawGallerySpacePages(
                    in: ctx,
                    space: space,
                    artImages: data.artImages,
                    unit: data.unit,
                    hardware: data.hardware,
                    nailDropMeters: data.nailDropMeters
                )
            }
        }
    }

    static func generateGalleryRoomReportPDF(
        space: GallerySpace,
        artImages: [UUID: UIImage],
        unit: ArtMeasurementUnit,
        hardware: ArtHangingHardware,
        nailDropMeters: Float
    ) -> Data {
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [
            kCGPDFContextTitle as String: "Wallwright · \(space.name) Hanging Report",
            kCGPDFContextCreator as String: "Wallwright"
        ]
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect, format: format)

        return renderer.pdfData { ctx in
            drawGallerySpacePages(
                in: ctx,
                space: space,
                artImages: artImages,
                unit: unit,
                hardware: hardware,
                nailDropMeters: nailDropMeters
            )
        }
    }

    static func writeTemporaryPDF(_ data: Data, fileName: String) -> URL? {
        let sanitized = fileName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(sanitized)
            .appendingPathExtension("pdf")
        do {
            try data.write(to: url, options: [.atomic])
            return url
        } catch {
            return nil
        }
    }

    @MainActor
    static func presentPrintDialog(pdfData: Data, jobName: String) {
        guard UIPrintInteractionController.isPrintingAvailable,
              UIPrintInteractionController.canPrint(pdfData) else { return }
        let controller = UIPrintInteractionController.shared
        let info = UIPrintInfo(dictionary: nil)
        info.outputType = .general
        info.jobName = jobName
        controller.printInfo = info
        controller.printingItem = pdfData
        controller.present(animated: true, completionHandler: nil)
    }

    // MARK: - Live Wall Page

    private static func drawWallCapturePage(in cg: CGContext, data: WallArtReportData) {
        var y = drawHeader(
            in: cg,
            title: "Wallwright · Wall Hanging & Nail Report",
            subtitle: "Hardware: \(data.hardware.rawValue) · Drop from top: \(data.unit.formatLength(data.nailDropMeters))"
        )

        guard !data.artworks.isEmpty else {
            drawText("No artworks detected on the current wall.", at: CGPoint(x: margin, y: y + 16), font: .systemFont(ofSize: 13), color: mutedInk)
            return
        }

        // Scaled Wall Elevation Diagram
        let diagramRect = CGRect(x: margin, y: y + 8, width: pageRect.width - margin * 2, height: 240)
        cg.setFillColor(wallFill.cgColor)
        cg.fill(diagramRect)
        cg.setStrokeColor(hairline.cgColor)
        cg.setLineWidth(1.0)
        cg.stroke(diagramRect)

        let sorted = data.artworks.sorted { lhs, rhs in
            let lx = lhs.screenCorners.isEmpty ? lhs.worldCenter.x : (lhs.screenCorners.map(\.x).reduce(0, +) / Float(lhs.screenCorners.count))
            let rx = rhs.screenCorners.isEmpty ? rhs.worldCenter.x : (rhs.screenCorners.map(\.x).reduce(0, +) / Float(rhs.screenCorners.count))
            return lx < rx
        }

        // Project artworks cleanly along wall plane horizontal axis
        let refNormal = simd_normalize(sorted[0].worldNormal)
        var rightAxis = SIMD3<Float>.zero
        for art in sorted where art.worldCorners.count == 4 {
            rightAxis += (art.worldCorners[1] - art.worldCorners[0]) + (art.worldCorners[2] - art.worldCorners[3])
        }
        rightAxis -= refNormal * simd_dot(rightAxis, refNormal)
        if simd_length_squared(rightAxis) < 1e-6 {
            let upRef = SIMD3<Float>(0, 1, 0)
            rightAxis = simd_cross(upRef, refNormal)
            if simd_length_squared(rightAxis) < 1e-6 { rightAxis = SIMD3<Float>(1, 0, 0) }
        }
        rightAxis = simd_normalize(rightAxis)

        let xs = sorted.map { simd_dot($0.worldCenter, rightAxis) }
        let ys = sorted.map { $0.worldCenter.y }
        var minX = Float.greatestFiniteMagnitude
        var maxX = -Float.greatestFiniteMagnitude
        var minY = Float.greatestFiniteMagnitude
        var maxY = -Float.greatestFiniteMagnitude
        for (i, art) in sorted.enumerated() {
            minX = min(minX, xs[i] - art.displayWidthMeters * 0.5)
            maxX = max(maxX, xs[i] + art.displayWidthMeters * 0.5)
            minY = min(minY, ys[i] - art.displayHeightMeters * 0.5)
            maxY = max(maxY, ys[i] + art.displayHeightMeters * 0.5)
        }
        let spanX = max(0.6, maxX - minX)
        let spanY = max(0.5, maxY - minY)
        let inner = diagramRect.insetBy(dx: 28, dy: 34)
        let scale = min(inner.width / CGFloat(spanX), inner.height / CGFloat(spanY))
        let midWorldX = (minX + maxX) * 0.5
        let midWorldY = (minY + maxY) * 0.5

        for (i, art) in sorted.enumerated() {
            let wPt = CGFloat(art.displayWidthMeters) * scale
            let hPt = CGFloat(art.displayHeightMeters) * scale
            let cxPt = inner.midX + CGFloat(xs[i] - midWorldX) * scale
            let cyPt = inner.midY - CGFloat(ys[i] - midWorldY) * scale
            let frameRect = CGRect(x: cxPt - wPt * 0.5, y: cyPt - hPt * 0.5, width: wPt, height: hPt)

            if let img = data.artImages[art.id] {
                img.draw(in: frameRect)
            } else {
                cg.setFillColor(UIColor.white.cgColor)
                cg.fill(frameRect)
            }
            cg.setStrokeColor(inkColor.cgColor)
            cg.setLineWidth(1.5)
            cg.stroke(frameRect)

            let guide = WallArtStudioManager.computeNailGuideMetrics(
                for: art,
                hardware: data.hardware,
                requestedDropMeters: data.nailDropMeters,
                floorY: data.floorY
            )
            let nailY = frameRect.minY + hPt * CGFloat(guide.normalizedYFractionFromTop)
            if guide.nailCount == 2 {
                let inset = min(wPt * 0.22, max(6, wPt * 0.14))
                drawNailCross(in: cg, at: CGPoint(x: frameRect.minX + inset, y: nailY))
                drawNailCross(in: cg, at: CGPoint(x: frameRect.maxX - inset, y: nailY))
            } else {
                drawNailCross(in: cg, at: CGPoint(x: frameRect.midX, y: nailY))
            }

            let lbl = "\(art.indexLabel)  \(data.unit.formatDimensions(width: art.displayWidthMeters, height: art.displayHeightMeters))"
            drawCenteredText(lbl, at: CGPoint(x: frameRect.midX, y: frameRect.minY - 11), font: .monospacedDigitSystemFont(ofSize: 8.5, weight: .semibold), color: inkColor)
        }

        y = diagramRect.maxY + 18

        // Tabular Hanging Schedule
        drawText("Hanging Schedule & Nail Measurements", at: CGPoint(x: margin, y: y), font: .systemFont(ofSize: 13, weight: .bold), color: inkColor)
        y += 22

        let cols: [CGFloat] = [margin, margin + 74, margin + 178, margin + 278, margin + 392]
        let headers = ["Piece", "Size (W × H)", "Drop from Top", "Nail Height (Floor)", "Notes"]
        drawTableRow(headers, cols: cols, y: y, font: .systemFont(ofSize: 9.5, weight: .bold), color: mutedInk)
        y += 16
        drawRule(in: cg, y: y - 3)

        for art in sorted {
            let guide = WallArtStudioManager.computeNailGuideMetrics(
                for: art,
                hardware: data.hardware,
                requestedDropMeters: data.nailDropMeters,
                floorY: data.floorY
            )
            let floorStr = guide.nailHeightFromFloorMeters.map { data.unit.formatLength($0) } ?? "Measure floor"
            let note = guide.dualNailSpacingMeters.map { "2 nails · \(data.unit.formatLength($0)) apart" } ?? data.hardware.rawValue
            let row = [
                art.indexLabel,
                data.unit.formatDimensions(width: art.displayWidthMeters, height: art.displayHeightMeters),
                data.unit.formatLength(guide.dropFromTopMeters),
                floorStr,
                note
            ]
            drawTableRow(row, cols: cols, y: y, font: .monospacedDigitSystemFont(ofSize: 9.5, weight: .regular), color: inkColor)
            y += 18
        }

        if !data.gaps.isEmpty {
            y += 8
            let gapStr = data.gaps.map { data.unit.formatLength($0.gapMeters) }.joined(separator: "  ·  ")
            drawText("Horizontal Gaps Between Pieces: \(gapStr)", at: CGPoint(x: margin, y: y), font: .monospacedDigitSystemFont(ofSize: 10, weight: .semibold), color: accentColor)
        }

        if let space = data.space {
            drawText("3D Modeled Space \"\(space.name)\" included on the following pages.", at: CGPoint(x: margin, y: pageRect.height - margin - 14), font: .systemFont(ofSize: 9.5), color: mutedInk)
        }
    }

    // MARK: - 3D Room Layout & Per-Wall Elevation Pages

    private static func drawGallerySpacePages(
        in ctx: UIGraphicsPDFRendererContext,
        space: GallerySpace,
        artImages: [UUID: UIImage],
        unit: ArtMeasurementUnit,
        hardware: ArtHangingHardware,
        nailDropMeters: Float
    ) {
        let cg = ctx.cgContext

        // Floor Plan Page
        ctx.beginPage()
        var y = drawHeader(
            in: cg,
            title: "\(space.name) · 3D Room Layout & Nail Guide",
            subtitle: String(
                format: "Footprint %@ × %@ · Ceiling %@ · Fixing: %@ (%@ drop)",
                unit.formatLength(space.boundingWidthMeters),
                unit.formatLength(space.boundingLengthMeters),
                unit.formatLength(space.ceilingHeightMeters),
                hardware.rawValue,
                unit.formatLength(nailDropMeters)
            )
        )

        let planRect = CGRect(x: margin, y: y + 8, width: pageRect.width - margin * 2, height: 310)
        cg.setFillColor(wallFill.cgColor)
        cg.fill(planRect)
        cg.setStrokeColor(hairline.cgColor)
        cg.stroke(planRect)

        // Compute bounds across all wall endpoints
        var minWX: Float = -1, maxWX: Float = 1, minWZ: Float = -1, maxWZ: Float = 1
        if !space.walls.isEmpty {
            minWX = Float.greatestFiniteMagnitude; maxWX = -Float.greatestFiniteMagnitude
            minWZ = Float.greatestFiniteMagnitude; maxWZ = -Float.greatestFiniteMagnitude
            for w in space.walls {
                minWX = min(minWX, min(w.start2D.x, w.end2D.x))
                maxWX = max(maxWX, max(w.start2D.x, w.end2D.x))
                minWZ = min(minWZ, min(w.start2D.y, w.end2D.y))
                maxWZ = max(maxWZ, max(w.start2D.y, w.end2D.y))
            }
        }
        let spanWX = max(1.0, maxWX - minWX)
        let spanWZ = max(1.0, maxWZ - minWZ)
        let innerPlan = planRect.insetBy(dx: 44, dy: 44)
        let pScale = min(innerPlan.width / CGFloat(spanWX), innerPlan.height / CGFloat(spanWZ))
        let midWX = (minWX + maxWX) * 0.5
        let midWZ = (minWZ + maxWZ) * 0.5

        func toPlanPt(_ p: SIMD2<Float>) -> CGPoint {
            CGPoint(
                x: innerPlan.midX + CGFloat(p.x - midWX) * pScale,
                y: innerPlan.midY + CGFloat(p.y - midWZ) * pScale
            )
        }

        for wall in space.walls {
            let p1 = toPlanPt(wall.start2D)
            let p2 = toPlanPt(wall.end2D)
            cg.setStrokeColor(inkColor.cgColor)
            cg.setLineWidth(4.0)
            cg.beginPath()
            cg.move(to: p1)
            cg.addLine(to: p2)
            cg.strokePath()

            // Highlight hung pieces in accent color along the wall
            for art in space.artworks where art.wallID == wall.id {
                let u1 = max(0, (art.horizontalOffsetMeters - art.widthMeters * 0.5) / max(0.1, wall.lengthMeters))
                let u2 = min(1, (art.horizontalOffsetMeters + art.widthMeters * 0.5) / max(0.1, wall.lengthMeters))
                let aStart = wall.start2D + (wall.end2D - wall.start2D) * u1 + wall.inwardNormal2D * 0.08
                let aEnd = wall.start2D + (wall.end2D - wall.start2D) * u2 + wall.inwardNormal2D * 0.08
                cg.setStrokeColor(accentColor.cgColor)
                cg.setLineWidth(4.5)
                cg.beginPath()
                cg.move(to: toPlanPt(aStart))
                cg.addLine(to: toPlanPt(aEnd))
                cg.strokePath()
            }

            let labelPos = toPlanPt(wall.center2D - wall.inwardNormal2D * 0.28)
            drawCenteredText("\(wall.label) (\(unit.formatLength(wall.lengthMeters)))", at: labelPos, font: .systemFont(ofSize: 9, weight: .bold), color: inkColor)
        }

        // Draw simplified straight-edge furniture / obstructions in plan view
        for obs in space.obstructions {
            let hw = obs.widthMeters * 0.5
            let hd = obs.depthMeters * 0.5
            let c = cosf(obs.yawRadians)
            let s = sinf(obs.yawRadians)
            let localPts = [
                SIMD2<Float>(-hw, -hd),
                SIMD2<Float>(hw, -hd),
                SIMD2<Float>(hw, hd),
                SIMD2<Float>(-hw, hd)
            ]
            let worldPts = localPts.map { lp in
                obs.center2D + SIMD2<Float>(lp.x * c + lp.y * s, -lp.x * s + lp.y * c)
            }
            cg.setFillColor(UIColor(red: 0.85, green: 0.82, blue: 0.77, alpha: 0.75).cgColor)
            cg.setStrokeColor(mutedInk.cgColor)
            cg.setLineWidth(1.0)
            cg.beginPath()
            for (k, wp) in worldPts.enumerated() {
                let pt = toPlanPt(wp)
                if k == 0 { cg.move(to: pt) } else { cg.addLine(to: pt) }
            }
            cg.closePath()
            cg.drawPath(using: .fillStroke)
            drawCenteredText(obs.label, at: toPlanPt(obs.center2D), font: .systemFont(ofSize: 7.5, weight: .semibold), color: mutedInk)
        }

        y = planRect.maxY + 18
        drawText("Walls Overview", at: CGPoint(x: margin, y: y), font: .systemFont(ofSize: 13, weight: .bold), color: inkColor)
        y += 20
        let cols: [CGFloat] = [margin, margin + 100, margin + 210, margin + 320]
        drawTableRow(["Wall", "Length", "Height", "Hung Artworks"], cols: cols, y: y, font: .systemFont(ofSize: 9.5, weight: .bold), color: mutedInk)
        y += 16
        drawRule(in: cg, y: y - 3)
        for wall in space.walls {
            let count = space.artworks.filter { $0.wallID == wall.id }.count
            drawTableRow(
                [wall.label, unit.formatLength(wall.lengthMeters), unit.formatLength(wall.heightMeters), "\(count) piece(s)"],
                cols: cols,
                y: y,
                font: .monospacedDigitSystemFont(ofSize: 9.5, weight: .regular),
                color: inkColor
            )
            y += 18
        }

        // Per-Wall Elevation + Nail Guide Pages (walls with art, or all walls if empty)
        let wallsWithArt = space.walls.filter { w in space.artworks.contains(where: { $0.wallID == w.id }) }
        let targetWalls = wallsWithArt.isEmpty ? space.walls : wallsWithArt

        for (idx, wall) in targetWalls.enumerated() {
            if idx % 2 == 0 {
                ctx.beginPage()
                y = drawHeader(
                    in: cg,
                    title: "\(space.name) · Wall Elevations & Nail Marks",
                    subtitle: "Hardware: \(hardware.rawValue) · Drop from top edge: \(unit.formatLength(nailDropMeters))"
                )
            } else {
                y += 16
            }

            let wallArts = space.artworks
                .filter { $0.wallID == wall.id }
                .sorted { $0.horizontalOffsetMeters < $1.horizontalOffsetMeters }

            drawText("\(wall.label) — \(unit.formatLength(wall.lengthMeters)) wide × \(unit.formatLength(wall.heightMeters)) high", at: CGPoint(x: margin, y: y), font: .systemFont(ofSize: 12, weight: .bold), color: inkColor)
            y += 18

            let boxW = pageRect.width - margin * 2
            let boxH: CGFloat = 158
            let availW = boxW - 24
            let availH = boxH - 28
            let wScale = min(availW / CGFloat(max(0.5, wall.lengthMeters)), availH / CGFloat(max(1.2, wall.heightMeters)))
            let drawnW = CGFloat(wall.lengthMeters) * wScale
            let drawnH = CGFloat(wall.heightMeters) * wScale
            let wallOriginX = margin + (boxW - drawnW) * 0.5
            let wallOriginY = y + (boxH - drawnH) * 0.5
            let wallRect = CGRect(x: wallOriginX, y: wallOriginY, width: drawnW, height: drawnH)

            cg.setFillColor(wallFill.cgColor)
            cg.fill(wallRect)
            cg.setStrokeColor(inkColor.cgColor)
            cg.setLineWidth(1.2)
            cg.stroke(wallRect)

            for art in wallArts {
                let aw = CGFloat(art.widthMeters) * wScale
                let ah = CGFloat(art.heightMeters) * wScale
                let cx = wallRect.minX + CGFloat(art.horizontalOffsetMeters) * wScale
                let cy = wallRect.maxY - CGFloat(art.centerHeightMeters) * wScale
                let aRect = CGRect(x: cx - aw * 0.5, y: cy - ah * 0.5, width: aw, height: ah)

                if let img = artImages[art.photoID] {
                    img.draw(in: aRect)
                } else {
                    cg.setFillColor(UIColor.white.cgColor)
                    cg.fill(aRect)
                }
                cg.setStrokeColor(inkColor.cgColor)
                cg.setLineWidth(1.2)
                cg.stroke(aRect)

                let dropClamped = min(art.heightMeters * 0.45, max(0.01, nailDropMeters))
                let nailY = aRect.minY + CGFloat(dropClamped / max(0.05, art.heightMeters)) * ah
                if hardware == .dRings {
                    let inset = min(aw * 0.22, max(5, aw * 0.14))
                    drawNailCross(in: cg, at: CGPoint(x: aRect.minX + inset, y: nailY))
                    drawNailCross(in: cg, at: CGPoint(x: aRect.maxX - inset, y: nailY))
                } else {
                    drawNailCross(in: cg, at: CGPoint(x: aRect.midX, y: nailY))
                }
            }

            y += boxH + 8

            if wallArts.isEmpty {
                drawText("No artworks hung on \(wall.label) yet.", at: CGPoint(x: margin, y: y), font: .systemFont(ofSize: 9.5), color: mutedInk)
                y += 18
            } else {
                let wCols: [CGFloat] = [margin, margin + 88, margin + 186, margin + 292, margin + 408]
                drawTableRow(["Artwork", "Size", "From Left Edge", "Nail Height (Floor)", "Drop / Nails"], cols: wCols, y: y, font: .systemFont(ofSize: 8.5, weight: .bold), color: mutedInk)
                y += 14
                drawRule(in: cg, y: y - 2)
                for (aIdx, art) in wallArts.enumerated() {
                    let drop = min(art.heightMeters * 0.45, max(0.01, nailDropMeters))
                    let nailHeightFloor = art.centerHeightMeters + art.heightMeters * 0.5 - drop
                    let nailDetail: String
                    if hardware == .dRings {
                        let span = max(0.08, art.widthMeters - 2.0 * min(0.08, art.widthMeters * 0.14))
                        nailDetail = "2 nails · \(unit.formatLength(span)) apart"
                    } else {
                        nailDetail = "\(unit.formatLength(drop)) down"
                    }
                    let row = [
                        art.title.isEmpty ? "Piece \(aIdx + 1)" : art.title,
                        unit.formatDimensions(width: art.widthMeters, height: art.heightMeters),
                        unit.formatLength(art.horizontalOffsetMeters),
                        unit.formatLength(nailHeightFloor),
                        nailDetail
                    ]
                    drawTableRow(row, cols: wCols, y: y, font: .monospacedDigitSystemFont(ofSize: 8.5, weight: .regular), color: inkColor)
                    y += 15
                }
            }
        }
    }

    // MARK: - Drawing Primitives

    private static func drawHeader(in cg: CGContext, title: String, subtitle: String) -> CGFloat {
        var y = margin
        drawText(title, at: CGPoint(x: margin, y: y), font: UIFont(name: "Georgia-Bold", size: 17) ?? .boldSystemFont(ofSize: 17), color: inkColor)
        y += 23
        drawText(subtitle, at: CGPoint(x: margin, y: y), font: .systemFont(ofSize: 10.5, weight: .medium), color: mutedInk)
        y += 18
        drawRule(in: cg, y: y)
        return y + 8
    }

    private static func drawRule(in cg: CGContext, y: CGFloat) {
        cg.setStrokeColor(hairline.cgColor)
        cg.setLineWidth(0.8)
        cg.beginPath()
        cg.move(to: CGPoint(x: margin, y: y))
        cg.addLine(to: CGPoint(x: pageRect.width - margin, y: y))
        cg.strokePath()
    }

    private static func drawNailCross(in cg: CGContext, at pt: CGPoint) {
        cg.setStrokeColor(accentColor.cgColor)
        cg.setLineWidth(1.5)
        cg.beginPath()
        cg.move(to: CGPoint(x: pt.x - 4, y: pt.y - 4))
        cg.addLine(to: CGPoint(x: pt.x + 4, y: pt.y + 4))
        cg.move(to: CGPoint(x: pt.x + 4, y: pt.y - 4))
        cg.addLine(to: CGPoint(x: pt.x - 4, y: pt.y + 4))
        cg.strokePath()
    }

    private static func drawTableRow(_ items: [String], cols: [CGFloat], y: CGFloat, font: UIFont, color: UIColor) {
        for (i, str) in items.enumerated() where i < cols.count {
            drawText(str, at: CGPoint(x: cols[i], y: y), font: font, color: color)
        }
    }

    private static func drawText(_ text: String, at origin: CGPoint, font: UIFont, color: UIColor) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        (text as NSString).draw(at: origin, withAttributes: attrs)
    }

    private static func drawCenteredText(_ text: String, at center: CGPoint, font: UIFont, color: UIColor) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let sz = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: CGPoint(x: center.x - sz.width * 0.5, y: center.y - sz.height * 0.5), withAttributes: attrs)
    }
}
