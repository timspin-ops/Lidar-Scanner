import ARKit
import SwiftUI
import UIKit

struct SpatialSoundscapeView: View {
    @StateObject private var engine = SpatialSoundscapeEngine()
    let onClose: () -> Void

    private enum ConsoleTab: String, CaseIterable, Identifiable {
        case synth = "SYNTH"
        case layers = "LAYERS"
        case effects = "FX RACK"
        var id: String { rawValue }
    }

    @State private var consoleExpanded = true
    @State private var activeTab: ConsoleTab = .synth

    var body: some View {
        ZStack {
            // Live camera feed background (world LiDAR or front TrueDepth) when toggled on
            let frontActive = engine.isTrueDepthSupported
                && ((engine.mode == .expression && engine.expressionCameraSource == .frontTrueDepth)
                    || (engine.mode == .dualHandTheremin && engine.useFrontTrueDepthForHands))
            if engine.showCameraFeed && (engine.isLiDARSupported || frontActive) {
                SoundscapeARBackground(session: engine.arSession)
                    .ignoresSafeArea()
                    .opacity(0.45)
            }

            LinearGradient(
                colors: [
                    Color(red: 0.02, green: 0.03, blue: 0.07).opacity(engine.showCameraFeed ? 0.55 : 1.0),
                    Color(red: 0.03, green: 0.01, blue: 0.09).opacity(engine.showCameraFeed ? 0.72 : 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            // Live 60fps LiDAR heatmap, mode overlays, oscilloscope & multi-touch performance pad
            GeometryReader { geo in
                ZStack {
                    soundscapeFieldCanvas
                    MultiTouchPerformanceOverlay { points in
                        engine.updateTouches(points, canvasSize: geo.size)
                    }
                }
            }
            .ignoresSafeArea()

            VStack(spacing: 10) {
                topBar
                modeSelectorBar
                liveTelemetryStrip
                if engine.mode == .expression {
                    expressionStatusStrip
                }
                Spacer()
                if consoleExpanded {
                    instrumentConsole
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
        .preferredColorScheme(.dark)
        .onAppear { engine.start() }
        .onDisappear { engine.stop() }
        .onChange(of: engine.mode) { _, newMode in
            if newMode == .multiLayer || newMode == .environmentalOrchestra || newMode == .dualHandTheremin {
                activeTab = .layers
            }
        }
    }

    // MARK: - Futuristic Canvas Visualizer

    private var soundscapeFieldCanvas: some View {
        Canvas { context, size in
            let motion = engine.motionSnapshot
            let cols = max(1, motion.heatmapWidth)
            let rows = max(1, motion.heatmapHeight)
            let cellW = size.width / CGFloat(cols)
            let cellH = size.height / CGFloat(rows)

            // 1. LiDAR depth-delta motion field
            if motion.heatmap.count == cols * rows {
                for r in 0..<rows {
                    for c in 0..<cols {
                        let energy = motion.heatmap[r * cols + c]
                        guard energy > 0.04 else { continue }
                        let x = (CGFloat(c) + 0.5) * cellW
                        let y = (CGFloat(r) + 0.5) * cellH
                        let radius = max(3, min(cellW, cellH) * CGFloat(0.28 + energy * 0.65))
                        let rect = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
                        let color = heatColor(for: energy)
                        context.fill(Path(ellipseIn: rect), with: .color(color.opacity(Double(min(0.85, energy * 0.9)))))
                    }
                }
            }

            // 2. Mode-specific spatial HUD overlays
            switch engine.mode {
            case .motionSonification:
                drawMotionVectorOverlay(context: &context, size: size, motion: motion)
            case .multiLayer:
                drawMultiLayerZones(context: &context, size: size, motion: motion)
            case .theremin, .dualHandTheremin:
                drawThereminReticles(context: &context, size: size, hands: engine.handSnapshot)
            case .environmentalOrchestra:
                drawOrchestraOrbs(context: &context, size: size, voices: engine.orchestraVoices)
            case .expression:
                drawExpressionAura(context: &context, size: size, expr: engine.expressionState)
            }

            // 3. Real-time stereo oscilloscope ribbon
            drawOscilloscope(context: &context, size: size, samples: engine.waveformSamples)
        }
        .allowsHitTesting(false)
    }

    private func heatColor(for energy: Float) -> Color {
        if energy > 0.72 {
            return Color(red: 0.98, green: 0.74, blue: 0.20)
        } else if energy > 0.38 {
            return Color(red: 0.62, green: 0.36, blue: 0.98)
        } else {
            return Color(red: 0.14, green: 0.88, blue: 0.95)
        }
    }

    private func drawMotionVectorOverlay(context: inout GraphicsContext, size: CGSize, motion: MotionAnalysisSnapshot) {
        let center = CGPoint(x: size.width * 0.5, y: size.height * 0.40)
        let ringRadius = CGFloat(44 + motion.motionMagnitude * 75)
        let ringRect = CGRect(x: center.x - ringRadius, y: center.y - ringRadius, width: ringRadius * 2, height: ringRadius * 2)
        context.stroke(
            Path(ellipseIn: ringRect),
            with: .color(Color.cyan.opacity(0.25 + Double(motion.motionMagnitude) * 0.55)),
            lineWidth: 1.5
        )

        let target = CGPoint(
            x: center.x + CGFloat(motion.motionDirection.x) * 85,
            y: center.y - CGFloat(motion.motionDirection.y) * 85
        )
        var beam = Path()
        beam.move(to: center)
        beam.addLine(to: target)
        context.stroke(beam, with: .color(Color.orange.opacity(0.8)), lineWidth: 2.2)

        let dot = CGRect(x: target.x - 6, y: target.y - 6, width: 12, height: 12)
        context.fill(Path(ellipseIn: dot), with: .color(Color.white))
    }

    private func drawMultiLayerZones(context: inout GraphicsContext, size: CGSize, motion: MotionAnalysisSnapshot) {
        let zoneColors: [Color] = [.cyan, .mint, .purple, .orange, .yellow]
        for (i, layer) in engine.layers.prefix(5).enumerated() {
            let m = motion.zones[layer.zone] ?? ZoneMotionMetrics()
            let anchor = layer.zone.normalizedAnchor
            let pt = CGPoint(x: CGFloat(anchor.x) * size.width, y: CGFloat(anchor.y) * size.height * 0.72)
            let r = CGFloat(24 + m.energy * 58)
            let color = zoneColors[i % zoneColors.count]
            let rect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
            context.fill(Path(ellipseIn: rect), with: .color(color.opacity(layer.enabled ? (0.14 + Double(m.energy) * 0.48) : 0.04)))
            context.stroke(Path(ellipseIn: rect), with: .color(color.opacity(layer.enabled ? 0.85 : 0.25)), lineWidth: 1.5)

            let tag = Text("\(layer.engine.shortName) · \(layer.zone.rawValue)")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(.white.opacity(layer.enabled ? 0.92 : 0.35))
            context.draw(tag, at: CGPoint(x: pt.x, y: pt.y))
        }
    }

    private func drawThereminReticles(context: inout GraphicsContext, size: CGSize, hands: HandTrackingSnapshot) {
        for step in 1...5 {
            let x = size.width * CGFloat(step) / 6.0
            var line = Path()
            line.move(to: CGPoint(x: x, y: size.height * 0.16))
            line.addLine(to: CGPoint(x: x, y: size.height * 0.62))
            context.stroke(line, with: .color(Color.white.opacity(0.06)), lineWidth: 0.7)
        }

        let slotColors: [Color] = [.cyan, .purple, .mint, Color(red: 0.98, green: 0.78, blue: 0.22)]

        func drawHand(_ hand: TrackedHandState, label: String, color: Color) {
            guard hand.detected else { return }
            let pt = CGPoint(x: CGFloat(hand.screenPosition.x) * size.width, y: CGFloat(hand.screenPosition.y) * size.height)
            let outerR = CGFloat(32 + hand.velocity * 16)
            let outerRect = CGRect(x: pt.x - outerR, y: pt.y - outerR, width: outerR * 2, height: outerR * 2)
            context.stroke(Path(ellipseIn: outerRect), with: .color(color.opacity(0.85)), lineWidth: 2)
            let innerRect = CGRect(x: pt.x - 10, y: pt.y - 10, width: 20, height: 20)
            context.fill(Path(ellipseIn: innerRect), with: .color(color))

            let readout = Text(String(format: "%@ · %.0fcm", label, hand.distanceMeters * 100))
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(.white)
            context.draw(readout, at: CGPoint(x: pt.x, y: pt.y - outerR - 12))
        }

        let active = hands.hands.filter(\.detected)
        if engine.mode == .dualHandTheremin && active.count >= 3 {
            var arc = Path()
            for (i, h) in active.enumerated() {
                let p = CGPoint(x: CGFloat(h.screenPosition.x) * size.width, y: CGFloat(h.screenPosition.y) * size.height)
                if i == 0 { arc.move(to: p) } else { arc.addLine(to: p) }
            }
            context.stroke(arc, with: .color(Color.white.opacity(0.28)), lineWidth: 1.5)

            for (i, h) in active.prefix(4).enumerated() {
                let chIdx = (h.slotIndex >= 0 && h.slotIndex < 4) ? h.slotIndex : i
                let chName = engine.handChannels[chIdx].engine.shortName
                drawHand(h, label: "CH\(chIdx + 1) \(chName)", color: slotColors[chIdx % slotColors.count])
            }
        } else {
            drawHand(hands.primaryHand, label: "HAND A · PITCH", color: .cyan)
            if engine.mode == .dualHandTheremin {
                drawHand(hands.secondaryHand, label: "HAND B · TIMBRE", color: .orange)
            }
        }
    }

    private func drawOrchestraOrbs(context: inout GraphicsContext, size: CGSize, voices: [OrchestraVoiceTelemetry]) {
        for (idx, v) in voices.enumerated() {
            let pt = CGPoint(
                x: CGFloat(v.screenPosition.x) * size.width,
                y: CGFloat(v.screenPosition.y) * size.height * 0.72
            )
            let isSpot = idx == 0
            let r = CGFloat(22 + v.energy * 42)
            let rect = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
            let fillCol: Color = isSpot ? .cyan : .purple
            context.fill(Path(ellipseIn: rect), with: .color(fillCol.opacity(0.16 + Double(v.energy) * 0.45)))
            context.stroke(Path(ellipseIn: rect), with: .color((isSpot ? Color.white : Color.cyan).opacity(0.85)), lineWidth: isSpot ? 2.2 : 1.2)
            let txt = Text(v.label)
                .font(.system(size: isSpot ? 10 : 8, weight: .bold, design: .monospaced))
                .foregroundColor(.white)
            context.draw(txt, at: CGPoint(x: pt.x, y: pt.y))
        }
    }

    private func drawExpressionAura(context: inout GraphicsContext, size: CGSize, expr: ExpressionState) {
        let center = CGPoint(x: size.width * 0.5 + CGFloat(expr.headTilt) * 65, y: size.height * 0.36)
        let r = CGFloat(55 + expr.mouthOpenAmount * 65 + expr.armSpread * 40)
        let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)

        let auraColor: Color
        if expr.smileAmount > expr.frownAmount + 0.10 {
            auraColor = Color(red: 0.98, green: 0.78, blue: 0.22)
        } else if expr.frownAmount > expr.smileAmount + 0.10 {
            auraColor = Color(red: 0.45, green: 0.38, blue: 0.98)
        } else {
            auraColor = .cyan
        }

        context.fill(Path(ellipseIn: rect), with: .color(auraColor.opacity(0.18 + Double(expr.mouthOpenAmount) * 0.25)))
        context.stroke(Path(ellipseIn: rect), with: .color(auraColor.opacity(0.85)), lineWidth: 2.0)

        // Glowing Body Pose Skeleton + Shoulder & Elbow Angle Readouts (Rear Person Mode)
        let sk = expr.skeleton
        func toPt(_ v: SIMD2<Float>?) -> CGPoint? {
            guard let v else { return nil }
            return CGPoint(x: CGFloat(v.x) * size.width, y: CGFloat(v.y) * size.height)
        }
        func drawBone(_ a: CGPoint?, _ b: CGPoint?, col: Color) {
            guard let a, let b else { return }
            var bone = Path()
            bone.move(to: a)
            bone.addLine(to: b)
            context.stroke(bone, with: .color(col.opacity(0.85)), lineWidth: 2.6)
        }
        func drawJoint(_ p: CGPoint?, col: Color) {
            guard let p else { return }
            context.fill(Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)), with: .color(col))
        }

        let ls = toPt(sk.leftShoulder), le = toPt(sk.leftElbow), lw = toPt(sk.leftWrist), lh = toPt(sk.leftHip)
        let rs = toPt(sk.rightShoulder), re = toPt(sk.rightElbow), rw = toPt(sk.rightWrist), rh = toPt(sk.rightHip)
        let nk = toPt(sk.neck), rt = toPt(sk.root)

        drawBone(nk, rt, col: .white.opacity(0.55))
        drawBone(ls, rs, col: .cyan)
        drawBone(lh, rh, col: .cyan.opacity(0.6))
        drawBone(ls, lh, col: .cyan.opacity(0.5))
        drawBone(rs, rh, col: .cyan.opacity(0.5))
        drawBone(ls, le, col: .mint)
        drawBone(le, lw, col: .mint)
        drawBone(rs, re, col: Color(red: 0.98, green: 0.78, blue: 0.22))
        drawBone(re, rw, col: Color(red: 0.98, green: 0.78, blue: 0.22))
        for j in [ls, le, lw, rs, re, rw] { drawJoint(j, col: .white) }

        if expr.poseAngles.valid {
            if let ls {
                let txt = Text("L \(Int(expr.poseAngles.leftArmToBodyDeg.rounded()))°")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(.mint)
                context.draw(txt, at: CGPoint(x: ls.x - 18, y: ls.y - 14))
            }
            if let le {
                let txt = Text("ELB \(Int(expr.poseAngles.leftElbowBendDeg.rounded()))°")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.85))
                context.draw(txt, at: CGPoint(x: le.x - 18, y: le.y + 14))
            }
            if let rs {
                let txt = Text("R \(Int(expr.poseAngles.rightArmToBodyDeg.rounded()))°")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(red: 0.98, green: 0.78, blue: 0.22))
                context.draw(txt, at: CGPoint(x: rs.x + 18, y: rs.y - 14))
            }
            if let re {
                let txt = Text("ELB \(Int(expr.poseAngles.rightElbowBendDeg.rounded()))°")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.85))
                context.draw(txt, at: CGPoint(x: re.x + 18, y: re.y + 14))
            }
        }

        let moodText = Text(expr.moodLabel.uppercased())
            .font(.system(size: 11, weight: .bold, design: .monospaced))
            .foregroundColor(.white)
        context.draw(moodText, at: CGPoint(x: center.x, y: center.y + r + 16))
    }

    private func drawOscilloscope(context: inout GraphicsContext, size: CGSize, samples: [Float]) {
        // Directional swish trail banner when fast horizontal motion fires
        if abs(engine.lastSwishDirection) > 0.1 {
            let dirArrow = engine.lastSwishDirection > 0 ? "SWISH >>>" : "<<< SWISH"
            let swishTxt = Text(dirArrow)
                .font(.system(size: 10, weight: .black, design: .monospaced))
                .foregroundColor(Color(red: 0.98, green: 0.74, blue: 0.20).opacity(0.9))
            context.draw(swishTxt, at: CGPoint(x: size.width * (engine.lastSwishDirection > 0 ? 0.75 : 0.25), y: size.height * 0.22))
        }
        guard samples.count > 1 else { return }
        let baseY = size.height * (consoleExpanded ? 0.44 : 0.72)
        let amp: CGFloat = 56
        var path = Path()
        for i in 0..<samples.count {
            let x = size.width * CGFloat(i) / CGFloat(samples.count - 1)
            let y = baseY - CGFloat(samples[i]) * amp
            if i == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        context.stroke(
            path,
            with: .linearGradient(
                Gradient(colors: [.cyan, Color(red: 0.65, green: 0.42, blue: 1.0), Color(red: 0.98, green: 0.74, blue: 0.20)]),
                startPoint: CGPoint(x: 0, y: baseY),
                endPoint: CGPoint(x: size.width, y: baseY)
            ),
            lineWidth: 2.2
        )
    }

    // MARK: - Top HUD Controls

    private var topBar: some View {
        HStack(spacing: 8) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.black.opacity(0.74))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.6))
            }

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(engine.isAudioRunning && !engine.isMuted ? Color.cyan : Color.orange)
                        .frame(width: 6, height: 6)
                    Text("SPATIAL SOUNDSCAPE")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                }
                Text(engine.isUpsideDownThereminActive ? "FLIPPED THEREMIN ACTIVE" : engine.statusBanner)
                    .font(.system(size: 9))
                    .foregroundStyle(engine.isUpsideDownThereminActive ? Color(red: 0.98, green: 0.74, blue: 0.20) : .white.opacity(0.6))
                    .lineLimit(1)
            }

            Spacer()

            Button {
                engine.showCameraFeed.toggle()
            } label: {
                Image(systemName: engine.showCameraFeed ? "camera.fill" : "moon.stars.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.black.opacity(0.74))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.6))
            }

            Button {
                engine.toggleMute()
            } label: {
                Image(systemName: engine.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(engine.isMuted ? .red : .cyan)
                    .frame(width: 34, height: 34)
                    .background(Color.black.opacity(0.74))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.6))
            }

            Button {
                withAnimation(.easeInOut(duration: 0.22)) {
                    consoleExpanded.toggle()
                }
            } label: {
                Image(systemName: consoleExpanded ? "chevron.down" : "slider.horizontal.3")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.black.opacity(0.74))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.6))
            }
        }
    }

    private var modeSelectorBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(SoundscapeMode.allCases) { m in
                    let active = engine.mode == m
                    Button {
                        engine.mode = m
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: m.iconName)
                                .font(.system(size: 10, weight: .semibold))
                            Text(m.shortLabel)
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .foregroundStyle(active ? .black : .white)
                        .background(active ? Color.cyan : Color.black.opacity(0.72))
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(active ? 0 : 0.16), lineWidth: 0.6))
                    }
                }
            }
        }
    }

    private var liveTelemetryStrip: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Text(engine.currentChordLabel)
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(red: 0.98, green: 0.74, blue: 0.20))
                    .clipShape(Capsule())

                Text(engine.activeNoteLabel)
                    .font(.system(size: 13, weight: .black, design: .monospaced))
                    .foregroundStyle(.cyan)
                if engine.activeFrequencyHz > 16 {
                    Text(String(format: "%.0f Hz", engine.activeFrequencyHz))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.black.opacity(0.74))
            .clipShape(Capsule())

            if engine.mode == .environmentalOrchestra && !engine.conductingLabel.isEmpty {
                Text("SPOT: \(engine.conductingLabel)")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.cyan)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.74))
                    .clipShape(Capsule())
            } else if engine.motionSnapshot.periodicityConfidence > 0.35 && engine.motionSnapshot.dominantMotionHz > 0.2 {
                Text(String(format: "OSC %.1fHz", engine.motionSnapshot.dominantMotionHz))
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.98, green: 0.74, blue: 0.20))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.72))
                    .clipShape(Capsule())
            }

            Spacer()

            Button {
                engine.arpeggiator.enabled.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "waveform.and.magnifyingglass")
                        .font(.system(size: 9, weight: .bold))
                    Text("ARP")
                        .font(.system(size: 9, weight: .black, design: .monospaced))
                }
                .foregroundStyle(engine.arpeggiator.enabled ? .black : .white.opacity(0.85))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(engine.arpeggiator.enabled ? Color.mint : Color.black.opacity(0.74))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(engine.arpeggiator.enabled ? 0 : 0.18), lineWidth: 0.6))
            }

            if engine.mode == .motionSonification {
                Picker("Style", selection: $engine.sonificationStyle) {
                    ForEach(SonificationStyle.allCases) { style in
                        Text(style.rawValue).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 170)
            } else if engine.mode == .expression {
                Picker("Camera", selection: $engine.expressionCameraSource) {
                    ForEach(ExpressionCameraSource.allCases) { src in
                        Text(src == .frontTrueDepth ? "TrueDepth" : "Person").tag(src)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 160)
            } else if engine.mode == .dualHandTheremin {
                HStack(spacing: 6) {
                    Text("\(engine.handSnapshot.handCount)/4 HANDS")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.cyan)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.74))
                        .clipShape(Capsule())

                    Button {
                        engine.useFrontTrueDepthForHands.toggle()
                    } label: {
                        Text(engine.useFrontTrueDepthForHands ? "TrueDepth" : "Rear LiDAR")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.cyan)
                            .clipShape(Capsule())
                    }
                }
            } else {
                HStack(spacing: 3) {
                    meterBar(value: engine.meterLeft)
                    meterBar(value: engine.meterRight)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.72))
                .clipShape(Capsule())
            }
        }
    }

    private var expressionStatusStrip: some View {
        let e = engine.expressionState
        return HStack(spacing: 6) {
            expressionBadge(title: "SMILE", value: e.smileAmount, color: Color(red: 0.98, green: 0.78, blue: 0.22))
            expressionBadge(title: "FROWN", value: e.frownAmount, color: .purple)
            expressionBadge(title: "MOUTH", value: e.mouthOpenAmount, color: .cyan)
            expressionBadge(title: e.source == .frontTrueDepth ? "BROW" : "ARMS", value: e.source == .frontTrueDepth ? e.browRaiseAmount : e.armHeight, color: .mint)
        }
    }

    private func expressionBadge(title: String, value: Float, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.75))
                Spacer()
                Text("\(Int((value * 100).rounded()))%")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(color)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.14))
                    Capsule().fill(color).frame(width: max(2, g.size.width * CGFloat(min(1, value))))
                }
            }
            .frame(height: 4)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.72))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func meterBar(value: Float) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Color.white.opacity(0.14)).frame(width: 30, height: 5)
            Capsule().fill(Color.cyan).frame(width: CGFloat(max(2, min(30, value * 30))), height: 5)
        }
    }

    // MARK: - Bottom Instrument Console (Synth · Layers/Orchestra · FX Rack)

    private var instrumentConsole: some View {
        VStack(spacing: 10) {
            Picker("Console", selection: $activeTab) {
                ForEach(ConsoleTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    switch activeTab {
                    case .synth:
                        synthControlsSection
                    case .layers:
                        layersOrOrchestraSection
                    case .effects:
                        effectsRackSection
                    }
                }
                .padding(.bottom, 4)
            }
            .frame(maxHeight: 235)
        }
        .padding(12)
        .background(Color(red: 0.05, green: 0.055, blue: 0.08).opacity(0.92))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.white.opacity(0.14), lineWidth: 0.8)
        )
    }

    private var synthControlsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("SYNTH ENGINE")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.55))

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 6) {
                ForEach(SynthEngineType.allCases) { eng in
                    let active = engine.selectedEngine == eng
                    Button {
                        engine.selectedEngine = eng
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: eng.iconName)
                                .font(.system(size: 10))
                            Text(eng.shortName)
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .foregroundStyle(active ? .black : .white)
                        .background(active ? Color.cyan : Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("SCALE")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                    Picker("Scale", selection: $engine.scale) {
                        ForEach(MusicalScale.allCases) { s in
                            Text(s.rawValue).tag(s)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(.cyan)
                }

                Spacer()

                VStack(alignment: .leading, spacing: 4) {
                    Text("ROOT")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                    Picker("Root", selection: $engine.rootSemitone) {
                        ForEach(0..<MusicalPitchMapper.rootNoteNames.count, id: \.self) { idx in
                            Text(MusicalPitchMapper.rootNoteNames[idx]).tag(idx)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(.cyan)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 4) {
                    Toggle("Evolve Chords", isOn: $engine.autoEvolveHarmony)
                        .font(.system(size: 10, weight: .semibold))
                        .tint(.cyan)
                    Toggle("Flip Theremin", isOn: $engine.autoFlipThereminEnabled)
                        .font(.system(size: 10, weight: .semibold))
                        .tint(.orange)
                }
            }

            if engine.scale == .custom {
                HStack(spacing: 4) {
                    ForEach(0..<12, id: \.self) { pc in
                        let selected = engine.customPitchClasses.contains(pc)
                        Button {
                            if selected {
                                if engine.customPitchClasses.count > 1 {
                                    engine.customPitchClasses.remove(pc)
                                }
                            } else {
                                engine.customPitchClasses.insert(pc)
                            }
                        } label: {
                            Text(MusicalPitchMapper.rootNoteNames[pc])
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .foregroundStyle(selected ? .black : .white.opacity(0.7))
                                .background(selected ? Color.cyan : Color.white.opacity(0.08))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }

            VStack(spacing: 6) {
                labeledSlider(
                    title: "THEREMIN PLAY RANGE",
                    value: $engine.thereminRangeMeters,
                    range: 0.22...1.20,
                    display: String(format: "%.1f ft (%d cm)", engine.thereminRangeMeters * 3.28084, Int((engine.thereminRangeMeters * 100).rounded()))
                )
                labeledSlider(
                    title: "SCALE QUANTIZE / GLIDE",
                    value: $engine.pitchQuantizeAmount,
                    range: 0...1,
                    display: "\(Int((engine.pitchQuantizeAmount * 100).rounded()))%"
                )
                labeledSlider(
                    title: "TINY MOVEMENT AMPLIFICATION",
                    value: $engine.tinyMovementBoost,
                    range: 1...5,
                    display: String(format: "%.1fx", engine.tinyMovementBoost)
                )

                Toggle("Directional Motion Swish (L ↔ R)", isOn: $engine.swishEnabled)
                    .font(.system(size: 10, weight: .semibold))
                    .tint(.cyan)
                    .padding(.top, 2)
            }

            Divider().background(Color.white.opacity(0.14))

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Toggle("ARPEGGIATOR + SWEEP FILTER", isOn: $engine.arpeggiator.enabled)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.mint)
                        .tint(.mint)
                }

                if engine.arpeggiator.enabled {
                    HStack(spacing: 8) {
                        Picker("Pattern", selection: $engine.arpeggiator.pattern) {
                            ForEach(ArpPattern.allCases) { pat in
                                Text(pat.rawValue).tag(pat)
                            }
                        }
                        .pickerStyle(.menu)
                        .tint(.mint)

                        Spacer()

                        Picker("Arp Engine", selection: $engine.arpeggiator.engine) {
                            ForEach(SynthEngineType.allCases) { eng in
                                Text(eng.shortName).tag(eng)
                            }
                        }
                        .pickerStyle(.menu)
                        .tint(.cyan)
                    }

                    labeledSlider(
                        title: "ARP TEMPO",
                        value: $engine.arpeggiator.bpm,
                        range: 65...170,
                        display: "\(Int(engine.arpeggiator.bpm.rounded())) BPM"
                    )
                    labeledSlider(
                        title: "FILTER SWEEP RATE",
                        value: $engine.arpeggiator.filterSweepRateHz,
                        range: 0.05...1.80,
                        display: String(format: "%.2f Hz", engine.arpeggiator.filterSweepRateHz)
                    )
                    labeledSlider(
                        title: "FILTER RESONANCE",
                        value: $engine.arpeggiator.filterResonance,
                        range: 0.10...0.85,
                        display: "\(Int((engine.arpeggiator.filterResonance * 100).rounded()))%"
                    )
                }
            }
        }
    }

    private var layersOrOrchestraSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if engine.mode == .environmentalOrchestra {
                Text("CONDUCTED ORCHESTRA (\(engine.orchestraVoices.count) ROLES)")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))

                if engine.orchestraVoices.isEmpty {
                    Text("Aim at a wall, desk, chair, or person to spotlight their instrument.")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.65))
                } else {
                    ForEach(Array(engine.orchestraVoices.enumerated()), id: \.element.id) { idx, v in
                        HStack {
                            Text(idx == 0 ? "★ \(v.label)" : v.label)
                                .font(.system(size: 11, weight: idx == 0 ? .bold : .medium))
                                .foregroundStyle(idx == 0 ? .cyan : .white.opacity(0.85))
                            Spacer()
                            Text(String(format: "%.1fm · %d%%", v.distanceMeters, Int(v.energy * 100)))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.cyan)
                        }
                        .padding(8)
                        .background(Color.white.opacity(idx == 0 ? 0.12 : 0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            } else if engine.mode == .dualHandTheremin {
                Text("4-HAND SWEEPING CHANNEL MIXER")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))

                ForEach($engine.handChannels) { $ch in
                    VStack(spacing: 6) {
                        HStack(spacing: 6) {
                            Toggle("", isOn: $ch.enabled)
                                .labelsHidden()
                                .tint(.cyan)
                                .scaleEffect(0.8)

                            Text(ch.name)
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)

                            Spacer()

                            Picker("Engine", selection: $ch.engine) {
                                ForEach(SynthEngineType.allCases) { eng in
                                    Text(eng.shortName).tag(eng)
                                }
                            }
                            .pickerStyle(.menu)
                            .tint(.cyan)
                        }
                        Slider(value: $ch.volume, in: 0...1)
                            .tint(.cyan)
                    }
                    .padding(8)
                    .background(Color.white.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            } else {
                Text("5-LAYER SPATIAL SOUNDSCAPE MIXER")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))

                ForEach($engine.layers) { $layer in
                    VStack(spacing: 6) {
                        HStack(spacing: 6) {
                            Toggle("", isOn: $layer.enabled)
                                .labelsHidden()
                                .tint(.cyan)
                                .scaleEffect(0.8)

                            Text(layer.name)
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)

                            Spacer()

                            Picker("Zone", selection: $layer.zone) {
                                ForEach(SpatialZone.allCases) { z in
                                    Text(z.rawValue).tag(z)
                                }
                            }
                            .pickerStyle(.menu)
                            .tint(.orange)

                            Picker("Engine", selection: $layer.engine) {
                                ForEach(SynthEngineType.allCases) { eng in
                                    Text(eng.shortName).tag(eng)
                                }
                            }
                            .pickerStyle(.menu)
                            .tint(.cyan)
                        }
                        Slider(value: $layer.volume, in: 0...1)
                            .tint(.cyan)
                    }
                    .padding(8)
                    .background(Color.white.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
        }
    }

    private var effectsRackSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("REAL-TIME MOTION FX RACK (10 PROCESSORS)")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.55))

            ForEach(AudioEffectID.allCases) { fxID in
                let binding = Binding<AudioEffectSlot>(
                    get: { engine.effects[fxID] },
                    set: { engine.effects[fxID] = $0 }
                )
                VStack(spacing: 4) {
                    HStack {
                        Toggle(fxID.rawValue, isOn: binding.enabled)
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .tint(.cyan)
                    }
                    if binding.wrappedValue.enabled {
                        HStack(spacing: 8) {
                            Text("WET")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.6))
                            Slider(value: binding.amount, in: 0...1)
                                .tint(.cyan)
                            Text("MOD")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.orange.opacity(0.85))
                            Slider(value: binding.motionMod, in: 0...1)
                                .tint(.orange)
                        }
                    }
                }
                .padding(8)
                .background(Color.white.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func labeledSlider(title: String, value: Binding<Float>, range: ClosedRange<Float>, display: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
                Text(display)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.cyan)
            }
            Slider(value: value, in: range)
                .tint(.cyan)
        }
    }
}

// MARK: - Live AR Camera Background

private struct SoundscapeARBackground: UIViewRepresentable {
    let session: ARSession

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.session = session
        view.automaticallyUpdatesLighting = false
        view.rendersMotionBlur = false
        return view
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {}
}

// MARK: - Multi-Touch Performance Overlay (1 & 2 Finger Playable Surface)

private struct MultiTouchPerformanceOverlay: UIViewRepresentable {
    let onTouches: ([CGPoint]) -> Void

    func makeUIView(context: Context) -> MultiTouchPadView {
        let v = MultiTouchPadView()
        v.backgroundColor = .clear
        v.isMultipleTouchEnabled = true
        v.onTouches = onTouches
        return v
    }

    func updateUIView(_ uiView: MultiTouchPadView, context: Context) {
        uiView.onTouches = onTouches
    }
}

private final class MultiTouchPadView: UIView {
    var onTouches: (([CGPoint]) -> Void)?
    private var orderedTouches: [UITouch] = []

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches where !orderedTouches.contains(t) {
            orderedTouches.append(t)
        }
        emit()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        emit()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        orderedTouches.removeAll { touches.contains($0) }
        emit()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        orderedTouches.removeAll { touches.contains($0) }
        emit()
    }

    private func emit() {
        let pts = orderedTouches.prefix(4).map { $0.location(in: self) }
        onTouches?(pts)
    }
}
