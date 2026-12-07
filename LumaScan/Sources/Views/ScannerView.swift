import MetalKit
import SwiftUI
import UIKit
import simd

struct ScannerView: View {
    @EnvironmentObject private var preferences: ScanPreferences

    let initialMode: ScanMode
    let onFinish: (CapturedScanPayload) -> Void
    let onCancel: () -> Void

    @StateObject private var manager = LiDARScanManager()
    @StateObject private var nightVision = NightVisionLiDARManager()

    @State private var activeMode: ScanMode
    @State private var nightSubMode: NightSubMode = .liveVision
    @State private var selectedPalette: NightPalette = .phosphor
    @State private var isFinishing = false
    @State private var sharedRenderer: PointCloudRenderer?

    init(
        initialMode: ScanMode,
        onFinish: @escaping (CapturedScanPayload) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.initialMode = initialMode
        self.onFinish = onFinish
        self.onCancel = onCancel
        _activeMode = State(initialValue: initialMode)
    }

    private var isStandaloneNightVision: Bool {
        activeMode == .night && nightSubMode == .liveVision
    }

    var body: some View {
        ZStack {
            ARMetalViewRepresentable(
                manager: manager,
                nightVision: nightVision,
                onRendererReady: { renderer in
                    if sharedRenderer == nil {
                        sharedRenderer = renderer
                    }
                }
            )
            .ignoresSafeArea()

            if !isStandaloneNightVision {
                ViewfinderBracketsView(isRecording: manager.isRecording)
                    .allowsHitTesting(false)
            }

            if !isStandaloneNightVision && manager.isRecording &&
                (manager.overlayMode == .qualityMap || manager.overlayMode == .unscannedMask) {
                UnscannedDirectionChevrons(direction: manager.coaching.unscannedDirection)
                    .allowsHitTesting(false)
            }

            VStack(spacing: 10) {
                topHUD
                Spacer()
                if isStandaloneNightVision {
                    nightVisionMiddleHUD
                } else {
                    middleHUD
                }
                bottomControls
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 16)
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            selectedPalette = preferences.nightPalette
            startCurrentSession()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            manager.pauseSession()
            nightVision.stop()
        }
    }

    // MARK: - Top HUD & Smart Coaching Banner

    private var topHUD: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    manager.pauseSession()
                    nightVision.stop()
                    onCancel()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.black.opacity(0.72))
                        .clipShape(Circle())
                        .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 0.5))
                }

                Spacer()

                if activeMode == .night {
                    Picker("Night Submode", selection: $nightSubMode) {
                        ForEach(NightSubMode.allCases) { sm in
                            Text(sm.rawValue).tag(sm)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                    .onChange(of: nightSubMode) { _, _ in
                        startCurrentSession()
                    }
                } else {
                    Picker("Overlay", selection: $manager.overlayMode) {
                        ForEach(LiveOverlayMode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 245)
                }

                Spacer()

                if !isStandaloneNightVision {
                    Button {
                        manager.resetCapture()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Color.black.opacity(0.72))
                            .clipShape(Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 0.5))
                    }
                } else {
                    Spacer().frame(width: 36)
                }
            }

            if isStandaloneNightVision {
                HStack(spacing: 8) {
                    Circle().fill(Color.green).frame(width: 6, height: 6)
                    Text("CAMERA OFF · INFRARED LIDAR")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.88))
                    if let minD = nightVision.nearestDistanceMeters {
                        Text(String(format: "· MIN %.2fm", minD))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(minD < 0.7 ? .orange : .green)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.black.opacity(0.76))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.5))
            } else {
                // High-visibility actionable guidance card
                HStack(spacing: 8) {
                    Image(systemName: manager.coaching.guidanceIcon)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(coachDotColor)

                    Text(manager.coaching.guidanceHint)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.78))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(coachDotColor.opacity(0.65), lineWidth: 1)
                )
            }
        }
    }

    // MARK: - Middle Spatial Instruments

    private var middleHUD: some View {
        HStack(alignment: .bottom) {
            if activeMode == .object {
                CoverageRingView(
                    sectorCoverage: manager.coaching.sectorCoverage,
                    elevationCoverage: manager.coaching.elevationCoverage,
                    overallCoverage: manager.coaching.overallCoverage
                )
            } else {
                ScanRadarView(
                    points: manager.radarPoints,
                    cameraPos: manager.radarCameraPos,
                    cameraYaw: manager.radarCameraYaw
                )
            }

            Spacer()

            DistanceGaugeView(
                distanceMeters: manager.coaching.distanceMeters,
                status: manager.coaching.distanceStatus
            )
        }
    }

    private var nightVisionMiddleHUD: some View {
        HStack {
            Spacer()
            DistanceGaugeView(
                distanceMeters: nightVision.centerDistanceMeters,
                status: .optimal
            )
        }
    }

    // MARK: - Bottom Controls, Quality Bar & Mode Wheel

    private var bottomControls: some View {
        VStack(spacing: 9) {
            if activeMode == .night {
                HStack(spacing: 8) {
                    ForEach(NightPalette.allCases) { palette in
                        Button {
                            selectedPalette = palette
                            preferences.nightPalette = palette
                            manager.nightPalette = palette
                            sharedRenderer?.setNightAppearance(
                                cameraHidden: true,
                                palette: palette
                            )
                        } label: {
                            Text(palette.rawValue.uppercased())
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(selectedPalette == palette ? .black : .white.opacity(0.75))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(selectedPalette == palette ? Color.white : Color.black.opacity(0.72))
                                .clipShape(Capsule())
                                .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.5))
                        }
                    }
                }
            } else {
                // Live Quality Meter + 4-stage legend so users understand Blue -> Red -> Amber -> Clear Studio
                VStack(spacing: 5) {
                    HStack(spacing: 8) {
                        Text("QUALITY \(Int((manager.coaching.qualityScore * 100).rounded()))%")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.14))
                                Capsule()
                                    .fill(qualityBarColor)
                                    .frame(width: max(4, geo.size.width * CGFloat(manager.coaching.qualityScore)))
                            }
                        }
                        .frame(height: 5)
                        Text("\(manager.coaching.voxelResolutionMM)mm · \(manager.coaching.keyframeCount) imgs")
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.68))
                    }

                    if manager.overlayMode == .qualityMap {
                        HStack(spacing: 10) {
                            legendDot(color: Color(red: 0.25, green: 0.55, blue: 1.0), text: "Unscanned")
                            legendDot(color: Color(red: 0.95, green: 0.28, blue: 0.24), text: "Rough")
                            legendDot(color: Color(red: 0.98, green: 0.72, blue: 0.18), text: "Good")
                            legendDot(color: Color.white, text: "Clear = Studio")
                        }
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.78))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.black.opacity(0.74))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.12), lineWidth: 0.5))
            }

            if !manager.isRecording {
                HStack(spacing: 18) {
                    ForEach(ScanMode.allCases) { m in
                        Button {
                            guard activeMode != m else { return }
                            activeMode = m
                            preferences.defaultMode = m
                            startCurrentSession()
                        } label: {
                            Text(m.shortLabel)
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .tracking(1.0)
                                .foregroundStyle(activeMode == m ? Color(red: 0.96, green: 0.72, blue: 0.18) : .white.opacity(0.55))
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.74))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.5))
            }

            if !isStandaloneNightVision {
                HStack(spacing: 36) {
                    Spacer()

                    Button {
                        manager.setRecording(!manager.isRecording)
                    } label: {
                        ZStack {
                            Circle()
                                .strokeBorder(.white, lineWidth: 3)
                                .frame(width: 72, height: 72)

                            if manager.isRecording {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(Color.red)
                                    .frame(width: 26, height: 26)
                            } else {
                                Circle()
                                    .fill(activeMode == .night ? Color.green : Color.white)
                                    .frame(width: 58, height: 58)
                            }
                        }
                    }

                    Button {
                        guard !isFinishing else { return }
                        isFinishing = true
                        Task {
                            let payload = await manager.finishAndBuildPayload()
                            manager.pauseSession()
                            onFinish(payload)
                        }
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: isFinishing ? "hourglass" : "checkmark")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.black)
                                .frame(width: 48, height: 48)
                                .background(canFinish ? Color.white : Color.white.opacity(0.20))
                                .clipShape(Circle())
                            Text("Done")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white)
                        }
                    }
                    .disabled(!canFinish || isFinishing)
                }
            } else {
                Text("Live Pitch-Black Viewer · Switch to Dark 3D above to save a model")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))
                    .padding(.vertical, 12)
            }
        }
    }

    // MARK: - Helpers

    private func legendDot(color: Color, text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text)
        }
    }

    private var qualityBarColor: Color {
        let q = manager.coaching.qualityScore
        if q >= 0.72 { return .green }
        if q >= 0.38 { return Color(red: 0.98, green: 0.72, blue: 0.18) }
        return Color(red: 0.95, green: 0.32, blue: 0.25)
    }

    private func startCurrentSession() {
        manager.nightPalette = selectedPalette
        let activeRenderer = sharedRenderer ?? manager.renderer ?? nightVision.renderer
        if activeMode == .night && nightSubMode == .liveVision {
            manager.pauseSession()
            if let r = activeRenderer {
                nightVision.attachRenderer(r)
                r.setNightAppearance(cameraHidden: true, palette: selectedPalette)
            }
            nightVision.start()
        } else {
            nightVision.stop()
            let darkFlag = (activeMode == .night && nightSubMode == .darkScan)
            if let r = activeRenderer {
                manager.renderer = r
            }
            manager.startSession(mode: activeMode, isDarkScan: darkFlag, preferences: preferences)
        }
    }

    private var canFinish: Bool {
        manager.coaching.voxelCount > 350 || manager.coaching.meshTriangleCount > 30
    }

    private var coachDotColor: Color {
        if !manager.coaching.isTrackingNormal { return .orange }
        if manager.coaching.speedStatus == .tooFast { return .yellow }
        if manager.coaching.qualityScore >= 0.72 && manager.isRecording { return .green }
        return manager.isRecording ? Color(red: 0.96, green: 0.72, blue: 0.18) : Color(red: 0.35, green: 0.68, blue: 1.0)
    }
}

// MARK: - Precision Corner Brackets & Directional Chevrons

private struct ViewfinderBracketsView: View {
    let isRecording: Bool

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let pad: CGFloat = 28
            let arm: CGFloat = 18
            let topOffset: CGFloat = 116
            let botOffset: CGFloat = 220
            let col = isRecording ? Color.white.opacity(0.45) : Color.white.opacity(0.26)

            Path { p in
                p.move(to: CGPoint(x: pad, y: topOffset + arm))
                p.addLine(to: CGPoint(x: pad, y: topOffset))
                p.addLine(to: CGPoint(x: pad + arm, y: topOffset))

                p.move(to: CGPoint(x: w - pad - arm, y: topOffset))
                p.addLine(to: CGPoint(x: w - pad, y: topOffset))
                p.addLine(to: CGPoint(x: w - pad, y: topOffset + arm))

                p.move(to: CGPoint(x: pad, y: h - botOffset - arm))
                p.addLine(to: CGPoint(x: pad, y: h - botOffset))
                p.addLine(to: CGPoint(x: pad + arm, y: h - botOffset))

                p.move(to: CGPoint(x: w - pad - arm, y: h - botOffset))
                p.addLine(to: CGPoint(x: w - pad, y: h - botOffset))
                p.addLine(to: CGPoint(x: w - pad, y: h - botOffset - arm))
            }
            .stroke(col, lineWidth: 1.5)
        }
    }
}

private struct UnscannedDirectionChevrons: View {
    let direction: SIMD2<Float>

    var body: some View {
        let len = simd_length(direction)
        ZStack {
            if len > 0.22 {
                if direction.x > 0.35 {
                    edgeBadge(symbol: "chevron.right", label: "SCAN RIGHT")
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.trailing, 18)
                } else if direction.x < -0.35 {
                    edgeBadge(symbol: "chevron.left", label: "SCAN LEFT")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 18)
                }

                if direction.y < -0.40 {
                    edgeBadge(symbol: "chevron.up", label: "TILT UP")
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(.top, 122)
                } else if direction.y > 0.40 {
                    edgeBadge(symbol: "chevron.down", label: "TILT DOWN")
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, 232)
                }
            }
        }
    }

    private func edgeBadge(symbol: String, label: String) -> some View {
        VStack(spacing: 2) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .bold))
            Text(label)
                .font(.system(size: 8, weight: .bold, design: .monospaced))
        }
        .foregroundStyle(Color(red: 0.45, green: 0.78, blue: 1.0))
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.68))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(red: 0.35, green: 0.65, blue: 1.0).opacity(0.55), lineWidth: 0.5)
        )
    }
}

struct ARMetalViewRepresentable: UIViewRepresentable {
    let manager: LiDARScanManager
    let nightVision: NightVisionLiDARManager
    var onRendererReady: ((PointCloudRenderer) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> MTKView {
        let mtkView = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        mtkView.backgroundColor = .black
        mtkView.preferredFramesPerSecond = 60
        if let renderer = PointCloudRenderer(mtkView: mtkView) {
            context.coordinator.renderer = renderer
            manager.renderer = renderer
            nightVision.attachRenderer(renderer)
            let callback = onRendererReady
            DispatchQueue.main.async {
                callback?(renderer)
            }
        }
        return mtkView
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        if let r = context.coordinator.renderer {
            if manager.renderer == nil { manager.renderer = r }
            if nightVision.renderer == nil { nightVision.attachRenderer(r) }
        }
    }

    final class Coordinator {
        var renderer: PointCloudRenderer?
    }
}
