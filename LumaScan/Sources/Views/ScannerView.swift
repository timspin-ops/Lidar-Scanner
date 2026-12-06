import MetalKit
import SwiftUI

struct ScannerView: View {
    let mode: ScanMode
    let onFinish: (CapturedScanPayload) -> Void
    let onCancel: () -> Void

    @StateObject private var manager = LiDARScanManager()
    @State private var isFinishing = false

    var body: some View {
        ZStack {
            ARMetalViewRepresentable(manager: manager)
                .ignoresSafeArea()

            // Subtle aiming reticle in center before recording starts
            if !manager.isRecording {
                Circle()
                    .strokeBorder(Color.cyan.opacity(0.75), style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
                    .frame(width: 92, height: 92)
                    .allowsHitTesting(false)
            }

            VStack(spacing: 12) {
                topHUD
                Spacer()
                middleHUD
                bottomControls
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 18)
        }
        .onAppear {
            manager.startSession(mode: mode)
        }
        .onDisappear {
            manager.pauseSession()
        }
    }

    private var topHUD: some View {
        VStack(spacing: 8) {
            HStack {
                Button {
                    manager.pauseSession()
                    onCancel()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(.ultraThinMaterial)
                        .clipShape(Circle())
                }

                Spacer()

                Picker("Overlay", selection: $manager.overlayMode) {
                    ForEach(LiveOverlayMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 215)
                .background(.ultraThinMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 10))

                Spacer()

                Button {
                    manager.resetCapture()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(.ultraThinMaterial)
                        .clipShape(Circle())
                }
            }

            // Live Coaching Pill
            HStack(spacing: 8) {
                Circle()
                    .fill(coachDotColor)
                    .frame(width: 9, height: 9)

                Text(manager.coaching.guidanceHint)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.ultraThinMaterial)
            .clipShape(Capsule())
        }
    }

    private var middleHUD: some View {
        HStack(alignment: .bottom) {
            if mode == .object {
                CoverageRingView(
                    sectorCoverage: manager.coaching.sectorCoverage,
                    elevationCoverage: manager.coaching.elevationCoverage,
                    overallCoverage: manager.coaching.overallCoverage
                )
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("ROOM COVERAGE")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.cyan)
                    Text("\(manager.coaching.pointCount / 1000)k pts")
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(.white)
                }
                .padding(10)
                .background(.ultraThinMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 14))
            }

            Spacer()

            DistanceGaugeView(
                distanceMeters: manager.coaching.distanceMeters,
                status: manager.coaching.distanceStatus
            )
        }
    }

    private var bottomControls: some View {
        VStack(spacing: 12) {
            HStack(spacing: 16) {
                Label("\(manager.coaching.pointCount / 1000)k pts", systemImage: "sparkles")
                Label("\(manager.coaching.meshTriangleCount / 1000)k tris", systemImage: "triangle")
                Label("\(manager.coaching.keyframeCount) photos", systemImage: "camera")
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial)
            .clipShape(Capsule())

            HStack(spacing: 36) {
                Spacer()

                // Main Record / Pause shutter
                Button {
                    manager.setRecording(!manager.isRecording)
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(.white, lineWidth: 4)
                            .frame(width: 76, height: 76)

                        if manager.isRecording {
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color.red)
                                .frame(width: 28, height: 28)
                        } else {
                            Circle()
                                .fill(Color(red: 0.16, green: 0.88, blue: 0.96))
                                .frame(width: 60, height: 60)
                        }
                    }
                }

                // Finish Button
                Button {
                    guard !isFinishing else { return }
                    isFinishing = true
                    Task {
                        let payload = await manager.finishAndBuildPayload()
                        manager.pauseSession()
                        onFinish(payload)
                    }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: isFinishing ? "hourglass" : "checkmark")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 52, height: 52)
                            .background(canFinish ? Color.mint : Color.white.opacity(0.25))
                            .clipShape(Circle())
                        Text("Finish")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                    }
                }
                .disabled(!canFinish || isFinishing)
            }
        }
    }

    private var canFinish: Bool {
        manager.coaching.meshTriangleCount > 10 || manager.coaching.pointCount > 100
    }

    private var coachDotColor: Color {
        if !manager.coaching.isTrackingNormal { return .orange }
        if manager.coaching.speedStatus == .tooFast { return .yellow }
        return manager.isRecording ? .mint : .cyan
    }
}

struct ARMetalViewRepresentable: UIViewRepresentable {
    let manager: LiDARScanManager

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> MTKView {
        let mtkView = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        mtkView.backgroundColor = .black
        mtkView.preferredFramesPerSecond = 60
        let renderer = PointCloudRenderer(mtkView: mtkView)
        context.coordinator.renderer = renderer
        manager.renderer = renderer
        return mtkView
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        if manager.renderer == nil {
            manager.renderer = context.coordinator.renderer
        }
    }

    final class Coordinator {
        var renderer: PointCloudRenderer?
    }
}
