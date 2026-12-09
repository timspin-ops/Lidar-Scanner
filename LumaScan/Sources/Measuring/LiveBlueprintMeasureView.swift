import ARKit
import SceneKit
import SwiftUI
import UIKit

struct LiveBlueprintMeasureView: View {
    @StateObject private var manager = LiveBlueprintMeasureManager()
    let onClose: () -> Void
    @State private var draggingPinID: UUID? = nil

    var body: some View {
        GeometryReader { geo in
            ZStack {
                BlueprintMeasureARViewRepresentable(manager: manager)
                    .ignoresSafeArea()
                    .onAppear { manager.updateViewportSize(geo.size) }
                    .onChange(of: geo.size) { _, newSize in
                        manager.updateViewportSize(newSize)
                    }

                // Subtle blueprint engineering grid when in 3D Blueprint Night Mode
                if manager.viewStyle == .nightBlueprint {
                    blueprintGridBackground
                        .allowsHitTesting(false)
                }

                // Live CAD bounding boxes, dimension leader lines, corner angles & laser tape pins
                cadOverlayCanvas
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                // Drag dropped laser pins anywhere on screen to refine measurements live
                if !manager.pinnedPoints.isEmpty {
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 4)
                                .onChanged { value in
                                    let w = max(CGFloat(1.0), geo.size.width)
                                    let h = max(CGFloat(1.0), geo.size.height)
                                    if draggingPinID == nil {
                                        let startNorm = SIMD2<Float>(
                                            max(0, min(1, Float(value.startLocation.x / w))),
                                            max(0, min(1, Float(value.startLocation.y / h)))
                                        )
                                        draggingPinID = manager.pinID(near: startNorm)
                                        if draggingPinID != nil {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        }
                                    }
                                    if let pinID = draggingPinID {
                                        let curNorm = SIMD2<Float>(
                                            max(0.02, min(0.98, Float(value.location.x / w))),
                                            max(0.05, min(0.92, Float(value.location.y / h)))
                                        )
                                        manager.movePin(pinID, to: curNorm)
                                    }
                                }
                                .onEnded { _ in
                                    draggingPinID = nil
                                }
                        )
                }

                VStack(spacing: 10) {
                    topHUD
                    statusBannerStrip
                    if let stairs = manager.stairMeasurement {
                        staircasePill(stairs)
                    }
                    Spacer()
                    bottomMeasurementConsole
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 16)
            }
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
                drawCADPill(
                    in: &context,
                    text: "\(feat.kind.rawValue) · \(u.formatLength(feat.widthMeters)) × \(u.formatLength(feat.heightMeters))",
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
                guard let sp = vAng.vertex.screenPosition,
                      let spPrev = vAng.prev.screenPosition,
                      let spNext = vAng.next.screenPosition else { continue }
                let pt = CGPoint(x: CGFloat(sp.x) * size.width, y: CGFloat(sp.y) * size.height)
                let ptPrev = CGPoint(x: CGFloat(spPrev.x) * size.width, y: CGFloat(spPrev.y) * size.height)
                let ptNext = CGPoint(x: CGFloat(spNext.x) * size.width, y: CGFloat(spNext.y) * size.height)
                drawProtractorAngleArc(
                    in: &context,
                    vertex: pt,
                    prev: ptPrev,
                    next: ptNext,
                    angleDegrees: vAng.angleDegrees,
                    accentColor: .cyan
                )
            }

            if let corner = manager.cornerAngle {
                let cp = CGPoint(
                    x: CGFloat(corner.screenPoint.x) * size.width,
                    y: CGFloat(corner.screenPoint.y) * size.height
                )
                let sweepRad = CGFloat(max(5.0, min(175.0, corner.angleDegrees)) * (Float.pi / 180.0))
                let halfSweep = sweepRad * 0.5
                let baseDir: CGFloat = -.pi * 0.5
                let armLen: CGFloat = 54.0
                let armA = CGPoint(x: cp.x + cos(baseDir - halfSweep) * armLen, y: cp.y + sin(baseDir - halfSweep) * armLen)
                let armB = CGPoint(x: cp.x + cos(baseDir + halfSweep) * armLen, y: cp.y + sin(baseDir + halfSweep) * armLen)
                var armsPath = Path()
                armsPath.move(to: armA)
                armsPath.addLine(to: cp)
                armsPath.addLine(to: armB)
                context.stroke(armsPath, with: .color(Color.cyan.opacity(0.70)), lineWidth: 1.6)
                drawProtractorAngleArc(
                    in: &context,
                    vertex: cp,
                    prev: armA,
                    next: armB,
                    angleDegrees: corner.angleDegrees,
                    accentColor: .cyan
                )
            }

            for (pin, sp) in zip(manager.pinnedPoints, pinScreenPts) {
                guard let pt = sp else { continue }
                let isDraggingThis = (pin.id == draggingPinID)
                let r: CGFloat = isDraggingThis ? 10 : 7
                if isDraggingThis {
                    context.fill(
                        Path(ellipseIn: CGRect(x: pt.x - 16, y: pt.y - 16, width: 32, height: 32)),
                        with: .color(GalleryTheme.accent.opacity(0.28))
                    )
                }
                context.fill(
                    Path(ellipseIn: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)),
                    with: .color(isDraggingThis ? GalleryTheme.accent : .cyan)
                )
                context.stroke(
                    Path(ellipseIn: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)),
                    with: .color(.white),
                    lineWidth: isDraggingThis ? 2.4 : 1.8
                )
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

        // Vertex dots + 360-style curved protractor arcs on interior angles
        for i in 0..<min(4, pts.count) {
            let vp = pts[i]
            let r: CGFloat = 5
            context.fill(Path(ellipseIn: CGRect(x: vp.x - r, y: vp.y - r, width: r * 2, height: r * 2)), with: .color(boxColor))
            context.stroke(Path(ellipseIn: CGRect(x: vp.x - r, y: vp.y - r, width: r * 2, height: r * 2)), with: .color(.white), lineWidth: 1.2)

            if i < measurement.cornerAnglesDeg.count {
                drawProtractorAngleArc(
                    in: &context,
                    vertex: vp,
                    prev: pts[(i + 3) % pts.count],
                    next: pts[(i + 1) % pts.count],
                    angleDegrees: measurement.cornerAnglesDeg[i],
                    accentColor: boxColor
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

        // Center architectural readout + Thickness
        let areaCenter = CGPoint(
            x: max(90, min(size.width - 90, 0.25 * (pts[0].x + pts[1].x + pts[2].x + pts[3].x))),
            y: max(145, min(size.height - 180, 0.25 * (pts[0].y + pts[1].y + pts[2].y + pts[3].y) - 12))
        )
        let thickTag = measurement.thicknessMeters.map { " · THICK \(u.formatLength($0))" } ?? ""
        drawCADPill(
            in: &context,
            text: "\(badgePrefix)\(measurement.kind.rawValue)\(thickTag)",
            at: CGPoint(x: areaCenter.x, y: areaCenter.y - 22),
            textColor: .white,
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

    private func drawProtractorAngleArc(
        in context: inout GraphicsContext,
        vertex: CGPoint,
        prev: CGPoint,
        next: CGPoint,
        angleDegrees: Float,
        accentColor: Color
    ) {
        let dx1 = prev.x - vertex.x
        let dy1 = prev.y - vertex.y
        let len1 = hypot(dx1, dy1)
        let dx2 = next.x - vertex.x
        let dy2 = next.y - vertex.y
        let len2 = hypot(dx2, dy2)
        guard len1 > 8, len2 > 8 else { return }

        let a1 = atan2(dy1, dx1)
        let a2 = atan2(dy2, dx2)
        var delta = a2 - a1
        while delta <= -.pi { delta += 2.0 * .pi }
        while delta > .pi { delta -= 2.0 * .pi }
        guard abs(delta) > 0.05 else { return }

        let radius = min(30.0, max(16.0, min(len1, len2) * 0.25))
        let isRightAngle = abs(angleDegrees - 90.0) <= 3.5
        let curveColor: Color = isRightAngle ? .mint : accentColor

        let steps = 20
        var wedge = Path()
        wedge.move(to: vertex)
        var outerArc = Path()
        var innerArc = Path()

        for s in 0...steps {
            let t = CGFloat(s) / CGFloat(steps)
            let ang = a1 + delta * t
            let pOuter = CGPoint(x: vertex.x + cos(ang) * radius, y: vertex.y + sin(ang) * radius)
            let pInner = CGPoint(x: vertex.x + cos(ang) * radius * 0.60, y: vertex.y + sin(ang) * radius * 0.60)
            wedge.addLine(to: pOuter)
            if s == 0 {
                outerArc.move(to: pOuter)
                innerArc.move(to: pInner)
            } else {
                outerArc.addLine(to: pOuter)
                innerArc.addLine(to: pInner)
            }
        }
        wedge.closeSubpath()

        context.fill(wedge, with: .color(curveColor.opacity(0.16)))
        context.stroke(innerArc, with: .color(curveColor.opacity(0.45)), lineWidth: 1.0)
        context.stroke(outerArc, with: .color(curveColor.opacity(0.95)), lineWidth: 2.0)

        let tickCount = max(2, Int((abs(delta) * 180.0 / .pi / 15.0).rounded()))
        for k in 0...tickCount {
            let t = CGFloat(k) / CGFloat(tickCount)
            let ang = a1 + delta * t
            let rStart = (k == 0 || k == tickCount || k == tickCount / 2) ? radius * 0.50 : radius * 0.72
            var tick = Path()
            tick.move(to: CGPoint(x: vertex.x + cos(ang) * rStart, y: vertex.y + sin(ang) * rStart))
            tick.addLine(to: CGPoint(x: vertex.x + cos(ang) * radius, y: vertex.y + sin(ang) * radius))
            context.stroke(tick, with: .color(curveColor.opacity(0.85)), lineWidth: 1.1)
        }

        if isRightAngle {
            let u1 = CGPoint(x: dx1 / len1, y: dy1 / len1)
            let u2 = CGPoint(x: dx2 / len2, y: dy2 / len2)
            let sqR = radius * 0.40
            let p1 = CGPoint(x: vertex.x + u1.x * sqR, y: vertex.y + u1.y * sqR)
            let p12 = CGPoint(x: vertex.x + (u1.x + u2.x) * sqR, y: vertex.y + (u1.y + u2.y) * sqR)
            let p2 = CGPoint(x: vertex.x + u2.x * sqR, y: vertex.y + u2.y * sqR)
            var sqPath = Path()
            sqPath.move(to: p1)
            sqPath.addLine(to: p12)
            sqPath.addLine(to: p2)
            context.stroke(sqPath, with: .color(Color.mint.opacity(0.92)), lineWidth: 1.4)
        }

        let bisector = a1 + delta * 0.5
        let labelR = radius + 11.0
        let labelPt = CGPoint(x: vertex.x + cos(bisector) * labelR, y: vertex.y + sin(bisector) * labelR)
        let isNearWhole = abs(angleDegrees - angleDegrees.rounded()) < 0.25
        let degText = isNearWhole
            ? String(format: "%.0f°", angleDegrees.rounded())
            : String(format: "%.1f°", angleDegrees)
        let resolved = context.resolve(
            Text(degText)
                .font(GalleryTheme.metric(11, weight: .bold))
                .foregroundColor(.white)
        )
        context.draw(resolved, at: labelPt)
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
                .font(GalleryTheme.metric(fontSize, weight: .bold))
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
        HStack(spacing: 6) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(GalleryTheme.body(13, weight: .bold))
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
            .frame(maxWidth: 175)

            Spacer()

            Button {
                manager.realignToLiveCamera()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(GalleryTheme.body(11, weight: .bold))
                    Text("Re-align")
                        .font(GalleryTheme.body(11, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .frame(height: 32)
                .background(GalleryTheme.accent.opacity(0.92))
                .clipShape(Capsule())
            }
            .accessibilityLabel("Re-align model to live camera")

            Button {
                manager.unit = (manager.unit == .metric) ? .imperial : .metric
            } label: {
                Text(manager.unit.shortLabel)
                    .font(GalleryTheme.body(11, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 9)
                    .frame(height: 32)
                    .background(Color.cyan)
                    .clipShape(Capsule())
            }

            Button {
                manager.isFrozen.toggle()
            } label: {
                Image(systemName: manager.isFrozen ? "play.fill" : "pause.fill")
                    .font(GalleryTheme.body(12, weight: .bold))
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
            Text(manager.isFrozen ? "Frozen · Locked on screen" : manager.trackingMessage)
                .font(GalleryTheme.body(11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.76))
        .clipShape(Capsule())
    }

    private func staircasePill(_ s: StairMeasurement) -> some View {
        let u = manager.unit
        return HStack(spacing: 8) {
            Image(systemName: "stairs")
                .font(GalleryTheme.body(11, weight: .bold))
                .foregroundStyle(.mint)
            Text("Stairs \(s.stepCount) steps · Riser \(u.formatLength(s.avgRiserMeters)) · Tread \(u.formatLength(s.avgTreadMeters)) · \(u.formatAngle(s.slopeAngleDeg))")
                .font(GalleryTheme.metric(11, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.80))
        .clipShape(Capsule())
        .overlay(Capsule().stroke(Color.mint.opacity(0.45), lineWidth: 0.8))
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
                metricCell(title: "AREA", value: t != nil ? u.formatArea(t!.areaSqMeters) : "—", accent: Color(red: 0.98, green: 0.78, blue: 0.22))
                if let thick = t?.thicknessMeters {
                    metricCell(title: "THICK", value: u.formatLength(thick), accent: .orange)
                }
            }

            // Pinned tape / polygon area summary when pins exist
            if !manager.pinnedPoints.isEmpty || !manager.lockedFeatures.isEmpty {
                HStack(spacing: 10) {
                    if !manager.lockedFeatures.isEmpty {
                        Text("Locked: \(manager.lockedFeatures.count)")
                            .font(GalleryTheme.metric(11, weight: .bold))
                            .foregroundStyle(.mint)
                    }
                    if !manager.pinnedPoints.isEmpty {
                        Text("Pins: \(manager.pinnedPoints.count)")
                            .font(GalleryTheme.metric(11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))

                        Text("Total: \(u.formatLength(p.totalLengthMeters))")
                            .font(GalleryTheme.metric(11, weight: .semibold))
                            .foregroundStyle(.yellow)

                        if let polyArea = p.polygonAreaSqMeters {
                            Text("Area: \(u.formatArea(polyArea))")
                                .font(GalleryTheme.metric(11, weight: .bold))
                                .foregroundStyle(.mint)
                        }
                    }
                    Spacer()
                    if !manager.lockedFeatures.isEmpty {
                        Button("Clear Locks") {
                            manager.clearLockedFeatures()
                        }
                        .font(GalleryTheme.body(11, weight: .semibold))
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
                            .font(GalleryTheme.body(12, weight: .semibold))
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
                .font(GalleryTheme.body(10, weight: .semibold))
                .foregroundStyle(.white.opacity(0.65))
                .lineLimit(1)
            Text(value)
                .font(GalleryTheme.metric(14, weight: .bold))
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
