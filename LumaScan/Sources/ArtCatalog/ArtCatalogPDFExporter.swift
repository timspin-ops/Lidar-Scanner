import Foundation
import UIKit
import simd

enum ArtCatalogPDFExporter {
    private static let pageRect = CGRect(x: 0, y: 0, width: 612, height: 792) // US Letter 72 dpi
    private static let margin: CGFloat = 38
    private static let inkColor = UIColor(red: 0.11, green: 0.11, blue: 0.10, alpha: 1.0)
    private static let mutedInk = UIColor(red: 0.42, green: 0.41, blue: 0.39, alpha: 1.0)
    private static let accentColor = UIColor(red: 0.722, green: 0.365, blue: 0.231, alpha: 1.0)
    private static let matFill = UIColor(red: 0.968, green: 0.960, blue: 0.941, alpha: 1.0)
    private static let hairline = UIColor(white: 0.84, alpha: 1.0)

    static func generateCatalogPDF(
        items: [CatalogArtworkItem],
        walls: [CatalogWallSegment],
        images: [UUID: UIImage],
        perPage: CatalogExportPerPage,
        unit: ArtMeasurementUnit,
        includeWallMap: Bool,
        catalogTitle: String
    ) -> Data {
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [
            kCGPDFContextTitle as String: catalogTitle,
            kCGPDFContextCreator as String: "Wallwright"
        ]
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect, format: format)

        let hasMapData = !walls.isEmpty || items.contains(where: { $0.mapPosition2D != nil })
        let showMapPage = includeWallMap && hasMapData
        let countPerPage = max(1, perPage.rawValue)
        let catalogPages = max(1, Int(ceil(Double(max(1, items.count)) / Double(countPerPage))))
        let totalPages = catalogPages + (showMapPage ? 1 : 0)

        return renderer.pdfData { ctx in
            var currentPage = 0

            if showMapPage {
                currentPage += 1
                ctx.beginPage()
                drawWallMapPage(
                    in: ctx.cgContext,
                    items: items,
                    walls: walls,
                    unit: unit,
                    catalogTitle: catalogTitle,
                    pageIndex: currentPage,
                    totalPages: totalPages
                )
            }

            if items.isEmpty {
                currentPage += 1
                ctx.beginPage()
                let y = drawHeader(in: ctx.cgContext, title: catalogTitle, subtitle: "No artworks currently in catalog")
                drawText("Walk & Scan walls or add photos to populate your catalog.", at: CGPoint(x: margin, y: y + 18), font: .systemFont(ofSize: 12), color: mutedInk)
                drawFooter(page: currentPage, total: totalPages)
                return
            }

            let cols = perPage.columns
            let rows = perPage.rows
            let spacing: CGFloat = perPage == .one ? 0 : 18

            for pageIdx in 0..<catalogPages {
                currentPage += 1
                ctx.beginPage()
                let topY = drawHeader(
                    in: ctx.cgContext,
                    title: catalogTitle,
                    subtitle: "\(items.count) cataloged work(s) · \(perPage.subtitle)"
                )

                let contentRect = CGRect(
                    x: margin,
                    y: topY + 12,
                    width: pageRect.width - margin * 2,
                    height: pageRect.height - topY - margin - 26
                )
                let cellW = (contentRect.width - spacing * CGFloat(max(0, cols - 1))) / CGFloat(cols)
                let cellH = (contentRect.height - spacing * CGFloat(max(0, rows - 1))) / CGFloat(rows)

                let startIdx = pageIdx * countPerPage
                let endIdx = min(items.count, startIdx + countPerPage)

                for i in startIdx..<endIdx {
                    let slot = i - startIdx
                    let r = slot / cols
                    let c = slot % cols
                    let cellRect = CGRect(
                        x: contentRect.minX + CGFloat(c) * (cellW + spacing),
                        y: contentRect.minY + CGFloat(r) * (cellH + spacing),
                        width: cellW,
                        height: cellH
                    )
                    drawArtworkCard(
                        in: ctx.cgContext,
                        rect: cellRect,
                        indexNumber: i + 1,
                        item: items[i],
                        image: images[items[i].id],
                        unit: unit,
                        compact: (perPage == .six)
                    )
                }

                drawFooter(page: currentPage, total: totalPages)
            }
        }
    }

    static func writeTemporaryPDF(_ data: Data, fileName: String) -> URL? {
        let safe = fileName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(safe)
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

    // MARK: - Wall Map Page

    private static func drawWallMapPage(
        in cg: CGContext,
        items: [CatalogArtworkItem],
        walls: [CatalogWallSegment],
        unit: ArtMeasurementUnit,
        catalogTitle: String,
        pageIndex: Int,
        totalPages: Int
    ) {
        var y = drawHeader(
            in: cg,
            title: "\(catalogTitle) · Gallery Wall Map",
            subtitle: "Mapped wall IDs (\(walls.count) wall(s)) & numbered artwork locations"
        )

        let mapRect = CGRect(x: margin, y: y + 10, width: pageRect.width - margin * 2, height: 340)
        cg.setFillColor(matFill.cgColor)
        cg.fill(mapRect)
        cg.setStrokeColor(hairline.cgColor)
        cg.setLineWidth(1.0)
        cg.stroke(mapRect)

        var pts: [SIMD2<Float>] = walls.flatMap { [$0.start2D, $0.end2D] }
        pts.append(contentsOf: items.compactMap(\.mapPosition2D))

        let minX = (pts.map(\.x).min() ?? -2)
        let maxX = (pts.map(\.x).max() ?? 2)
        let minZ = (pts.map(\.y).min() ?? -2)
        let maxZ = (pts.map(\.y).max() ?? 2)
        let spanX = max(1.5, maxX - minX)
        let spanZ = max(1.5, maxZ - minZ)
        let inner = mapRect.insetBy(dx: 42, dy: 42)
        let scale = min(inner.width / CGFloat(spanX), inner.height / CGFloat(spanZ))
        let midX = (minX + maxX) * 0.5
        let midZ = (minZ + maxZ) * 0.5

        func toPt(_ p: SIMD2<Float>) -> CGPoint {
            CGPoint(
                x: inner.midX + CGFloat(p.x - midX) * scale,
                y: inner.midY + CGFloat(p.y - midZ) * scale
            )
        }

        for wall in walls {
            let p1 = toPt(wall.start2D)
            let p2 = toPt(wall.end2D)
            cg.setStrokeColor(inkColor.cgColor)
            cg.setLineWidth(4.0)
            cg.beginPath()
            cg.move(to: p1)
            cg.addLine(to: p2)
            cg.strokePath()

            let lblPos = toPt(wall.center2D - wall.normal2D * 0.25)
            drawCenteredText(wall.label, at: lblPos, font: .systemFont(ofSize: 9, weight: .bold), color: inkColor)
        }

        for (i, item) in items.enumerated() {
            guard let pos = item.mapPosition2D else { continue }
            let pt = toPt(pos)
            let dotRect = CGRect(x: pt.x - 8, y: pt.y - 8, width: 16, height: 16)
            cg.setFillColor(accentColor.cgColor)
            cg.fillEllipse(in: dotRect)
            drawCenteredText("\(i + 1)", at: pt, font: .monospacedDigitSystemFont(ofSize: 8.5, weight: .bold), color: .white)
        }

        y = mapRect.maxY + 18
        drawText("Wall Location Index", at: CGPoint(x: margin, y: y), font: .systemFont(ofSize: 12.5, weight: .bold), color: inkColor)
        y += 18

        let cols: [CGFloat] = [margin, margin + 36, margin + 175, margin + 290, margin + 405]
        for (i, item) in items.prefix(12).enumerated() {
            let row = [
                "#\(i + 1)",
                item.title,
                "\(item.roomName) · \(item.wallLabel)",
                unit.formatDimensions(width: item.widthMeters, height: item.heightMeters),
                item.artistOrNotes
            ]
            for (cIdx, val) in row.enumerated() where cIdx < cols.count {
                drawText(val, at: CGPoint(x: cols[cIdx], y: y), font: .monospacedDigitSystemFont(ofSize: 9, weight: .regular), color: inkColor)
            }
            y += 16
        }

        drawFooter(page: pageIndex, total: totalPages)
    }

    // MARK: - Artwork Card Rendering

    private static func drawArtworkCard(
        in cg: CGContext,
        rect: CGRect,
        indexNumber: Int,
        item: CatalogArtworkItem,
        image: UIImage?,
        unit: ArtMeasurementUnit,
        compact: Bool
    ) {
        let metaHeight: CGFloat = compact ? 52 : 62
        let plateRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: max(40, rect.height - metaHeight))

        cg.setFillColor(matFill.cgColor)
        cg.fill(plateRect)
        cg.setStrokeColor(hairline.cgColor)
        cg.setLineWidth(1.0)
        cg.stroke(plateRect)

        let imgInsetRect = plateRect.insetBy(dx: 10, dy: 10)
        if let image {
            let fitted = aspectFitRect(imageSize: image.size, in: imgInsetRect)
            image.draw(in: fitted)
            cg.setStrokeColor(UIColor(white: 0.15, alpha: 0.25).cgColor)
            cg.setLineWidth(0.75)
            cg.stroke(fitted)
        } else {
            drawCenteredText("No Image", at: CGPoint(x: imgInsetRect.midX, y: imgInsetRect.midY), font: .systemFont(ofSize: 10), color: mutedInk)
        }

        let numStr = String(format: "#%02d", indexNumber)
        let titleFont = UIFont(name: "Georgia-Bold", size: compact ? 10.5 : 12.5) ?? .boldSystemFont(ofSize: compact ? 10.5 : 12.5)
        let dimFont = UIFont.monospacedDigitSystemFont(ofSize: compact ? 9.5 : 11, weight: .semibold)
        let subFont = UIFont.systemFont(ofSize: compact ? 8.5 : 9.5, weight: .regular)

        var textY = plateRect.maxY + 6
        drawText("\(numStr)  \(item.title)", at: CGPoint(x: rect.minX + 2, y: textY), font: titleFont, color: inkColor, maxWidth: rect.width - 4)
        textY += compact ? 14 : 17

        let dimText = unit.formatDimensions(width: item.widthMeters, height: item.heightMeters)
        drawText(dimText, at: CGPoint(x: rect.minX + 2, y: textY), font: dimFont, color: accentColor, maxWidth: rect.width - 4)
        textY += compact ? 13 : 15

        let loc = item.artistOrNotes.isEmpty
            ? "\(item.roomName) · \(item.wallLabel) · Scanned \(item.scannedAt.formatted(date: .abbreviated, time: .omitted))"
            : "\(item.roomName) · \(item.wallLabel) · \(item.artistOrNotes)"
        drawText(loc, at: CGPoint(x: rect.minX + 2, y: textY), font: subFont, color: mutedInk, maxWidth: rect.width - 4)
    }

    private static func aspectFitRect(imageSize: CGSize, in bounds: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return bounds }
        let s = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let w = imageSize.width * s
        let h = imageSize.height * s
        return CGRect(x: bounds.midX - w * 0.5, y: bounds.midY - h * 0.5, width: w, height: h)
    }

    // MARK: - Header / Footer / Text

    private static func drawHeader(in cg: CGContext, title: String, subtitle: String) -> CGFloat {
        var y = margin
        let titleFont = UIFont(name: "Georgia-Bold", size: 17) ?? .boldSystemFont(ofSize: 17)
        drawText(title, at: CGPoint(x: margin, y: y), font: titleFont, color: inkColor)
        y += 22
        drawText(subtitle, at: CGPoint(x: margin, y: y), font: .systemFont(ofSize: 10.5, weight: .medium), color: mutedInk)
        y += 17
        cg.setStrokeColor(hairline.cgColor)
        cg.setLineWidth(0.8)
        cg.beginPath()
        cg.move(to: CGPoint(x: margin, y: y))
        cg.addLine(to: CGPoint(x: pageRect.width - margin, y: y))
        cg.strokePath()
        return y + 6
    }

    private static func drawFooter(page: Int, total: Int) {
        let footer = "Wallwright Art Catalog · Page \(page) of \(total)"
        drawCenteredText(footer, at: CGPoint(x: pageRect.midX, y: pageRect.height - margin + 12), font: .systemFont(ofSize: 9), color: mutedInk)
    }

    private static func drawText(_ text: String, at origin: CGPoint, font: UIFont, color: UIColor, maxWidth: CGFloat? = nil) {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: para]
        if let maxWidth {
            (text as NSString).draw(with: CGRect(x: origin.x, y: origin.y, width: maxWidth, height: font.lineHeight + 4), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs, context: nil)
        } else {
            (text as NSString).draw(at: origin, withAttributes: attrs)
        }
    }

    private static func drawCenteredText(_ text: String, at center: CGPoint, font: UIFont, color: UIColor) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let sz = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: CGPoint(x: center.x - sz.width * 0.5, y: center.y - sz.height * 0.5), withAttributes: attrs)
    }
}
