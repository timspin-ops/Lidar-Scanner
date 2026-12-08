import ARKit
import SceneKit
import SwiftUI
import UIKit

struct LiveBlueprintMeasureView: View {
    @StateObject private var manager = LiveBlueprintMeasureManager()
    let onClose: () -> Void

    var body: some View {
        ZStack {
            BlueprintMeasureARViewRepresentable(manager: manager)
                .ignoresSafeArea()

            // Subtle blueprint engineering grid when in 3D Blueprint Night Mode
            if manager.viewStyle == .nightBlueprint {
                blueprintGridBackground
                    .allowsHitTesting(false)
            }

            // Live CAD bounding boxes, dimension leader lines, corner angles & laser tape pins
            cadOverlayCanvas
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack(spacing: 10) {
                topHUD
                statusBannerStrip
                if let stairs = manager.stairMeasurement {
                    staircasePill(stairs)
                }
                if let corner = manager.cornerAngle {
                    cornerAnglePill(corner)
                }
                Spacer()
                bottomMeasurementConsole
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 16)
        }
        .preferredColorScheme(.dark)
        .onAppear { manager.start() }
        .onDisappear { manager.stop() }
    }

    // MARK: - Subtle CAD Blueprint Grid Overlay (Night Mode)

    private var blueprintGridBackground: some View {
        Canvas { context, size in
            let step: CGFloat = 32
            var path = Path()
            var x: CGFloat = 0
            while x <= size.width {
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                x += step
            }
            var y: CGFloat = 0
            while y <= size.height {
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                y += step
            }
            context.stroke(path, with: .color(Color.cyan.opacity(0.08)), lineWidth: 0.6)
        }
        .ignoresSafeArea()
    }

    // MARK: - Full-Screen Live CAD Dimension & Laser Tape Overlay

    private var cadOverlayCanvas: some View {
        Canvas { context, size in
            let u = manager.unit

            // 1. Multi-Feature Scene Scan Quads (other doors, walls & surfaces visible simultaneously)
            for feat in manager.sceneFeatures where feat.cornerScreenPoints.count >= 4 {
                let fPts = feat.cornerScreenPoints.map {
                    CGPoint(x: CGFloat($0.x) * size.width, y: CGFloat($0.y) * size.height)
                }
                var poly = Path()
                poly.move(to: fPts[0])
                for i in 1..<fPts.count { poly.addLine(to: fPts[i]) }
                poly.closeSubpath()

                context.fill(poly, with: .color(Color.cyan.opacity(0.05)))
                context.stroke(poly, with: .color(Color.cyan.opacity(0.55)), lineWidth: 1.4)

                let cx = 0.25 * (fPts[0].x + fPts[1].x + fPts[2].x + fPts[3].x)
                let cy = 0.25 * (fPts[0].y + fPts[1].y + fPts[2].y + fPts[3].y)
                let sq = feat.isSquare90 ? " 90°" : ""
                drawCADPill(
                    in: &context,
                    text: "\(feat.kind.rawValue)\(sq) · \(u.formatLength(feat.widthMeters)) × \(u.formatLength(feat.heightMeters))",
                    at: CGPoint(x: cx, y: cy),
                    textColor: .white,
                    borderColor: .cyan.opacity(0.65),
                    fontSize: 12
                )
            }

            // 2. User-Locked Persistent Blueprint Features
            for locked in manager.lockedFeatures where locked.projectedCorners.count >= 4 {
                let lPts = locked.projectedCorners.map {
                    CGPoint(x: CGFloat($0.x) * size.width, y: CGFloat($0.y) * size.height)
                }
                drawMeasuredQuad(
                    in: &context,
                    pts: lPts,
                    measurement: locked.measurement,
                    unit: u,
                    boxColor: .mint,
                    size: size,
                    isPrimary: true,
                    badgePrefix: "LOCKED · "
                )
            }

            // 3. Live Crosshair Target Bounding Quad (All Vertices, Edge Lengths, Thickness & 90° Frame Status)
            if let target = manager.targetMeasurement, target.cornerScreenPoints.count >= 4 {
                let pts = target.cornerScreenPoints.map {
                    CGPoint(x: CGFloat($0.x) * size.width, y: CGFloat($0.y) * size.height)
                }
                let boxColor: Color = (target.kind == .doorway || target.kind == .door || target.kind == .window)
                    ? Color(red: 1.0, green: 0.78, blue: 0.22)
                    : .cyan
                drawMeasuredQuad(
                    in: &context,
                    pts: pts,
                    measurement: target,
                    unit: u,
                    boxColor: boxColor,
                    size: size,
                    isPrimary: true,
                    badgePrefix: ""
                )
            }

            // 4. Pinned Laser Tape Points, Segments, Angles & Shaded Polygon Area
            let pinScreenPts: [CGPoint?] = manager.pinnedPoints.map { p in
                guard let sp = p.screenPosition else { return nil }
                return CGPoint(x: CGFloat(sp.x) * size.width, y: CGFloat(sp.y) * size.height)
            }

            if manager.pinnedSummary.isClosedPolygon, pinScreenPts.allSatisfy({ $0 != nil }), pinScreenPts.count >= 3 {
                let valid = pinScreenPts.compactMap { $0 }
                var fillPath = Path()
                fillPath.move(to: valid[0])
                for i in 1..<valid.count { fillPath.addLine(to: valid[i]) }
                fillPath.closeSubpath()
                context.fill(fillPath, with: .color(Color.mint.opacity(0.18)))

                if let polyArea = manager.pinnedSummary.polygonAreaSqMeters {
                    let cx = valid.map(\.x).reduce(0, +) / CGFloat(valid.count)
                    let cy = valid.map(\.y).reduce(0, +) / CGFloat(valid.count)
                    drawCADPill(
                        in: &context,
                        text: "AREA \(u.formatArea(polyArea))",
                        at: CGPoint(x: cx, y: cy),
                        textColor: .mint,
                        borderColor: .mint,
                        fontSize: 15
                    )
                }
            }

            for seg in manager.pinnedSummary.segments {
                guard let spA = seg.from.screenPosition, let spB = seg.to.screenPosition else { continue }
                let a = CGPoint(x: CGFloat(spA.x) * size.width, y: CGFloat(spA.y) * size.height)
                let b = CGPoint(x: CGFloat(spB.x) * size.width, y: CGFloat(spB.y) * size.height)
                var line = Path()
                line.move(to: a)
                line.addLine(to: b)
                context.stroke(line, with: .color(Color.white), lineWidth: 2.6)

                let mid = CGPoint(x: 0.5 * (a.x + b.x), y: 0.5 * (a.y + b.y) - 14)
                drawCADPill(
                    in: &context,
                    text: u.formatLength(seg.lengthMeters),
                    at: mid,
                    textColor: .yellow,
                    borderColor: .yellow.opacity(0.75),
                    fontSize: 14
                )
            }

            for vAng in manager.pinnedSummary.vertexAngles {
                guard let sp = vAng.vertex.screenPosition else { continue }
                let pt = CGPoint(x: CGFloat(sp.x) * size.width, y: CGFloat(sp.y) * size.height)
                let sq = abs(vAng.angleDegrees - 90.0) <= 3.5 ? " (90°)" : ""
                drawCADPill(
                    in: &context,
                    text: "∠ \(u.formatAngle(vAng.angleDegrees))\(sq)",
                    at: CGPoint(x: pt.x, y: pt.y + 22),
                    textColor: .cyan,
                    borderColor: .cyan.opacity(0.75),
                    fontSize: 14
                )
            }

            for pt in pinScreenPts.compactMap({ $0 }) {
                let r: CGFloat = 7
                context.fill(Path(ellipseIn: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)), with: .color(.cyan))
                context.stroke(Path(ellipseIn: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)), with: .color(.white), lineWidth: 1.8)
            }

            // 5. Center Precision Laser Crosshair
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
            let ringR: CGFloat = 20
            context.stroke(
                Path(ellipseIn: CGRect(x: center.x - ringR, y: center.y - ringR, width: ringR * 2, height: ringR * 2)),
                with: .color((manager.targetMeasurement != nil ? Color.cyan : Color.white).opacity(0.88)),
                lineWidth: 1.8
            )
            context.fill(
                Path(ellipseIn: CGRect(x: center.x - 3.5, y: center.y - 3.5, width: 7, height: 7)),
                with: .color(.white)
            )
            if let dist = manager.crosshairDistanceMeters {
                drawCADPill(
                    in: &context,
                    text: u.formatLength(dist),
                    at: CGPoint(x: center.x, y: center.y + 38),
                    textColor: .white,
                    borderColor: .cyan.opacity(0.7),
                    fontSize: 14
                )
            }
        }
    }

    private func drawMeasuredQuad(
        in context: inout GraphicsContext,
        pts: [CGPoint],
        measurement: LiveTargetMeasurement,
        unit u: MeasurementUnit,
        boxColor: Color,
        size: CGSize,
        isPrimary: Bool,
        badgePrefix: String
    ) {
        var poly = Path()
        poly.move(to: pts[0])
        for i in 1..<pts.count { poly.addLine(to: pts[i]) }
        poly.closeSubpath()

        context.fill(poly, with: .color(boxColor.opacity(0.10)))
        context.stroke(poly, with: .color(boxColor.opacity(0.92)), lineWidth: 2.2)

        // Vertex dots + exact interior corner angles (V1..V4)
        for i in 0..<min(4, pts.count) {
            let vp = pts[i]
            let r: CGFloat = 5
            context.fill(Path(ellipseIn: CGRect(x: vp.x - r, y: vp.y - r, width: r * 2, height: r * 2)), with: .color(boxColor))
            context.stroke(Path(ellipseIn: CGRect(x: vp.x - r, y: vp.y - r, width: r * 2, height: r * 2)), with: .color(.white), lineWidth: 1.2)

            if i < measurement.cornerAnglesDeg.count {
                let deg = measurement.cornerAnglesDeg[i]
                let isRight = abs(deg - 90.0) <= 3.5
                let xShift: CGFloat = (i == 0 || i == 3) ? 26 : -26
                let yShift: CGFloat = (i < 2) ? 18 : -18
                let badgePos = CGPoint(
                    x: min(size.width - 42, max(42, vp.x + xShift)),
                    y: min(size.height - 160, max(105, vp.y + yShift))
                )
                drawCADPill(
                    in: &context,
                    text: "V\(i + 1) \(u.formatAngle(deg))\(isRight ? " ✓" : "")",
                    at: badgePos,
                    textColor: isRight ? .mint : .white,
                    borderColor: boxColor.opacity(0.8),
                    fontSize: 12
                )
            }
        }

        // Large high-contrast W & H dimension pills
        let topMid = CGPoint(
            x: max(70, min(size.width - 70, 0.5 * (pts[0].x + pts[1].x))),
            y: max(112, min(pts[0].y, pts[1].y) - 20)
        )
        let rightMid = CGPoint(
            x: min(size.width - 62, max(pts[1].x, pts[2].x) - 10),
            y: max(145, min(size.height - 170, 0.5 * (pts[1].y + pts[2].y)))
        )

        drawCADPill(
            in: &context,
            text: "W: \(u.formatLength(measurement.widthMeters))",
            at: topMid,
            textColor: boxColor,
            borderColor: boxColor,
            fontSize: 15
        )

        drawCADPill(
            in: &context,
            text: "H: \(u.formatLength(measurement.heightMeters))",
            at: rightMid,
            textColor: boxColor,
            borderColor: boxColor,
            fontSize: 15
        )

        // Center architectural readout + 90° Frame Status + Thickness
        let areaCenter = CGPoint(
            x: max(90, min(size.width - 90, 0.25 * (pts[0].x + pts[1].x + pts[2].x + pts[3].x))),
            y: max(145, min(size.height - 180, 0.25 * (pts[0].y + pts[1].y + pts[2].y + pts[3].y) - 12))
        )
        let squareTag = measurement.isSquare90 ? " · 90° SQUARE FRAME" : ""
        let thickTag = measurement.thicknessMeters.map { " · THICK \(u.formatLength($0))" } ?? ""
        drawCADPill(
            in: &context,
            text: "\(badgePrefix)\(measurement.kind.rawValue)\(squareTag)\(thickTag)",
            at: CGPoint(x: areaCenter.x, y: areaCenter.y - 22),
            textColor: measurement.isSquare90 ? .mint : .white,
            borderColor: boxColor,
            fontSize: 13
        )
        drawCADPill(
            in: &context,
            text: "AREA: \(u.formatArea(measurement.areaSqMeters))",
            at: CGPoint(x: areaCenter.x, y: areaCenter.y + 8),
            textColor: .white,
            borderColor: boxColor.opacity(0.85),
            fontSize: 15
        )
    }

    private func drawCADPill(
        in context: inout GraphicsContext,
        text: String,
        at point: CGPoint,
        textColor: Color,
        borderColor: Color,
        fontSize: CGFloat = 14
    ) {
        let resolved = context.resolve(
            Text(text)
                .font(.system(size: fontSize, weight: .black, design: .monospaced))
                .foregroundColor(textColor)
        )
        let textSize = resolved.measure(in: CGSize(width: 420, height: 60))
        let padX: CGFloat = 8
        let padY: CGFloat = 4
        let rect = CGRect(
            x: point.x - (textSize.width * 0.5 + padX),
            y: point.y - (textSize.height * 0.5 + padY),
            width: textSize.width + padX * 2,
            height: textSize.height + padY * 2
        )
        let bg = Path(roundedRect: rect, cornerRadius: 7)
        context.fill(bg, with: .color(Color(red: 0.025, green: 0.045, blue: 0.095).opacity(0.88)))
        context.stroke(bg, with: .color(borderColor.opacity(0.85)), lineWidth: 1.1)
        context.draw(resolved, at: point)
    }

    // MARK: - Top HUD Controls

    private var topHUD: some View {
        HStack(spacing: 8) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.black.opacity(0.75))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.6))
            }

            Picker("View", selection: $manager.viewStyle) {
                ForEach(BlueprintViewStyle.allCases) { style in
                    Text(style.rawValue).tag(style)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 205)

            Spacer()

            Button {
                manager.unit = (manager.unit == .metric) ? .imperial : .metric
            } label: {
                Text(manager.unit.shortLabel)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(Color.cyan)
                    .clipShape(Capsule())
            }

            Button {
                manager.isFrozen.toggle()
            } label: {
                Image(systemName: manager.isFrozen ? "play.fill" : "pause.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(manager.isFrozen ? .black : .white)
                    .frame(width: 34, height: 34)
                    .background(manager.isFrozen ? Color(red: 0.98, green: 0.74, blue: 0.20) : Color.black.opacity(0.75))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.6))
            }
        }
    }

    private var statusBannerStrip: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(manager.isFrozen ? Color.orange : (manager.targetMeasurement != nil ? Color.cyan : Color.green))
                .frame(width: 6, height: 6)
            Text(manager.isFrozen ? "FROZEN · LOCKED ON SCREEN" : manager.trackingMessage.uppercased())
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.74))
        .clipShape(Capsule())
    }

    private func staircasePill(_ s: StairMeasurement) -> some View {
        let u = manager.unit
        return HStack(spacing: 8) {
            Image(systemName: "stairs")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.mint)
            Text("STAIRS \(s.stepCount) STEPS · RISER \(u.formatLength(s.avgRiserMeters)) · TREAD \(u.formatLength(s.avgTreadMeters)) · \(u.formatAngle(s.slopeAngleDeg))")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.80))
        .clipShape(Capsule())
        .overlay(Capsule().stroke(Color.mint.opacity(0.45), lineWidth: 0.8))
    }

    private func cornerAnglePill(_ c: CornerAngleMeasurement) -> some View {
        Text("\(c.label.uppercased()): \(manager.unit.formatAngle(c.angleDegrees))")
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(.cyan)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.76))
            .clipShape(Capsule())
    }

    // MARK: - Bottom Live Measurement & Laser Tape Console

    private var bottomMeasurementConsole: some View {
        let u = manager.unit
        let t = manager.targetMeasurement
        let p = manager.pinnedSummary

        return VStack(spacing: 10) {
            // Live auto-measured readout row
            HStack(spacing: 8) {
                metricCell(title: t?.kind.rawValue ?? "TARGET", value: t != nil ? u.formatLength(t!.distanceMeters) : "—", accent: .white)
                metricCell(title: "WIDTH", value: t != nil ? u.formatLength(t!.widthMeters) : "—", accent: .cyan)
                metricCell(title: "HEIGHT", value: t != nil ? u.formatLength(t!.heightMeters) : "—", accent: .cyan)
                if let thick = t?.thicknessMeters {
                    metricCell(title: "THICK", value: u.formatLength(thick), accent: .orange)
                } else {
                    metricCell(title: "AREA", value: t != nil ? u.formatArea(t!.areaSqMeters) : "—", accent: Color(red: 0.98, green: 0.78, blue: 0.22))
                }
                metricCell(title: (t?.isSquare90 == true) ? "FRAME" : "TILT", value: (t?.isSquare90 == true) ? "90° SQ" : (t != nil ? u.formatAngle(t!.surfaceAngleDeg) : "—"), accent: .mint)
            }

            // Pinned tape / polygon area summary when pins exist
            if !manager.pinnedPoints.isEmpty || !manager.lockedFeatures.isEmpty {
                HStack(spacing: 10) {
                    if !manager.lockedFeatures.isEmpty {
                        Text("LOCKED: \(manager.lockedFeatures.count)")
                            .font(.system(size: 11, weight: .black, design: .monospaced))
                            .foregroundStyle(.mint)
                    }
                    if !manager.pinnedPoints.isEmpty {
                        Text("PINS: \(manager.pinnedPoints.count)")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.75))

                        Text("TOTAL: \(u.formatLength(p.totalLengthMeters))")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.yellow)

                        if let polyArea = p.polygonAreaSqMeters {
                            Text("AREA: \(u.formatArea(polyArea))")
                                .font(.system(size: 11, weight: .black, design: .monospaced))
                                .foregroundStyle(.mint)
                        }
                    }
                    Spacer()
                    if !manager.lockedFeatures.isEmpty {
                        Button("Clear Locks") {
                            manager.clearLockedFeatures()
                        }
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 4)
            }

            // Action strip
            HStack(spacing: 8) {
                Button {
                    manager.dropPinAtCrosshair()
                } label: {
                    Label("Drop Pin", systemImage: "plus.viewfinder")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                        .background(Color.cyan)
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                }

                if manager.targetMeasurement != nil {
                    Button {
                        manager.lockCurrentTargetToBlueprint()
                    } label: {
                        Label("Lock Target", systemImage: "bookmark.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12)
                            .frame(height: 42)
                            .background(Color.mint)
                            .clipShape(RoundedRectangle(cornerRadius: 11))
                    }
                }

                if manager.pinnedPoints.count >= 3 {
                    Button {
                        manager.toggleClosePolygon()
                    } label: {
                        Text(manager.closePolygon ? "Open Loop" : "Close Area")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(manager.closePolygon ? .black : .mint)
                            .padding(.horizontal, 12)
                            .frame(height: 42)
                            .background(manager.closePolygon ? Color.mint : Color.white.opacity(0.10))
                            .clipShape(RoundedRectangle(cornerRadius: 11))
                    }
                }

                if !manager.pinnedPoints.isEmpty {
                    Button {
                        manager.undoLastPin()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 42, height: 42)
                            .background(Color.white.opacity(0.10))
                            .clipShape(RoundedRectangle(cornerRadius: 11))
                    }

                    Button {
                        manager.clearPins()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.red)
                            .frame(width: 42, height: 42)
                            .background(Color.white.opacity(0.10))
                            .clipShape(RoundedRectangle(cornerRadius: 11))
                    }
                }
            }
        }
        .padding(12)
        .background(Color(red: 0.045, green: 0.055, blue: 0.085).opacity(0.92))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.cyan.opacity(0.28), lineWidth: 0.8)
        )
    }

    private func metricCell(title: String, value: String, accent: Color) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.65))
                .lineLimit(1)
            Text(value)
                .font(.system(size: 14, weight: .black, design: .monospaced))
                .foregroundStyle(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }
}

// MARK: - ARSCNView Wrapper (Camera AR + Solid 3D Blueprint Night Mode)

private struct BlueprintMeasureARViewRepresentable: UIViewRepresentable {
    let manager: LiveBlueprintMeasureManager

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.session = manager.arSession
        view.automaticallyUpdatesLighting = true
        view.rendersMotionBlur = false
        let initialBg = view.scene.background.contents
        manager.attachSceneView(view, initialBackground: initialBg)
        return view
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {}
}
