import SwiftUI
import UIKit

struct HealRescanView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: ScanStore

    let metadata: ScanMetadata
    let existingMesh: ScanMesh
    let existingCloud: PointCloudData
    let onApplied: (ScanMetadata, ScanMesh, PointCloudData) -> Void

    private enum HealStep {
        case pickSpot
        case capturePatch
        case reviewResult
    }

    @StateObject private var scanManager = LiDARScanManager()
    @State private var step: HealStep = .pickSpot
    @State private var selectedRegion: HealRegion?
    @State private var radiusMeters: Float = 0.22
    @State private var hotspots: [HealRegion] = []

    @State private var healedMesh: ScanMesh?
    @State private var healedCloud: PointCloudData?
    @State private var showingAfter = true
    @State private var isFusing = false

    var body: some View {
        ZStack {
            Color(red: 0.043, green: 0.059, blue: 0.090)
                .ignoresSafeArea()

            switch step {
            case .pickSpot:
                pickSpotView
            case .capturePatch:
                capturePatchView
            case .reviewResult:
                reviewView
            }
        }
        .onAppear {
            hotspots = existingMesh.lowConfidenceHotspots(maxCount: 4)
            if selectedRegion == nil, let first = hotspots.first {
                selectedRegion = HealRegion(center: first.center, radius: radiusMeters)
            }
        }
        .onDisappear {
            scanManager.pauseSession()
        }
    }

    // MARK: - Step 1: Pick Weak / Blurry Spot

    private var pickSpotView: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Cancel") { dismiss() }
                    .foregroundStyle(.white.opacity(0.8))
                Spacer()
                Text("1. Tap Area to Heal")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                Text("Step 1/3")
                    .font(.caption)
                    .foregroundStyle(.cyan)
            }
            .padding()

            ZStack(alignment: .top) {
                SceneKitModelView(
                    mesh: existingMesh,
                    pointCloud: existingCloud,
                    renderMode: .qualityHeatmap,
                    healSphere: selectedRegion,
                    hotspotSuggestions: hotspots
                ) { tappedPoint in
                    selectedRegion = HealRegion(center: tappedPoint, radius: radiusMeters)
                }

                Text(selectedRegion == nil
                     ? "Tap any red/amber spot on your model"
                     : "Green sphere marks the area to rescan")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial)
                    .clipShape(Capsule())
                    .padding(.top, 10)
            }

            VStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Patch Radius")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Spacer()
                        Text("\(Int((radiusMeters * 100).rounded())) cm")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.mint)
                    }
                    Slider(value: $radiusMeters, in: 0.10...0.45, step: 0.02)
                        .tint(.mint)
                        .onChange(of: radiusMeters) { _, newValue in
                            if var region = selectedRegion {
                                region.radius = newValue
                                selectedRegion = region
                            }
                        }
                }

                Button {
                    startHealCapture()
                } label: {
                    HStack {
                        Image(systemName: "camera.viewfinder")
                        Text("Rescan Selected Area")
                            .fontWeight(.bold)
                    }
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .background(selectedRegion != nil ? Color.mint : Color.white.opacity(0.2))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                }
                .disabled(selectedRegion == nil)
            }
            .padding(18)
            .background(Color.white.opacity(0.05))
        }
    }

    // MARK: - Step 2: Relocalize & Rescan Target Patch

    private var capturePatchView: some View {
        ZStack {
            ARMetalViewRepresentable(manager: scanManager)
                .ignoresSafeArea()

            VStack(spacing: 14) {
                HStack {
                    Button {
                        scanManager.pauseSession()
                        step = .pickSpot
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(.ultraThinMaterial)
                            .clipShape(Circle())
                    }

                    Spacer()

                    Text(scanManager.isRelocalized ? "Aligned — Sweep Green Sphere" : "Aligning with Original Scan…")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(scanManager.isRelocalized ? Color.mint.opacity(0.75) : Color.orange.opacity(0.8))
                        .clipShape(Capsule())

                    Spacer()
                    Spacer().frame(width: 40)
                }

                Text(scanManager.coaching.guidanceHint)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial)
                    .clipShape(Capsule())

                Spacer()

                VStack(spacing: 10) {
                    ProgressView(value: Double(scanManager.healProgress))
                        .tint(.mint)
                        .frame(width: 220)
                    Text("Patch Detail: \(Int((scanManager.healProgress * 100).rounded()))%")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                }
                .padding(12)
                .background(.ultraThinMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 14))

                HStack(spacing: 32) {
                    Button {
                        scanManager.setRecording(!scanManager.isRecording)
                    } label: {
                        ZStack {
                            Circle()
                                .strokeBorder(.white, lineWidth: 4)
                                .frame(width: 74, height: 74)
                            if scanManager.isRecording {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.red)
                                    .frame(width: 26, height: 26)
                            } else {
                                Circle()
                                    .fill(Color.mint)
                                    .frame(width: 58, height: 58)
                            }
                        }
                    }

                    Button {
                        finishHealCapture()
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: isFusing ? "hourglass" : "checkmark")
                                .font(.title3.weight(.bold))
                                .foregroundStyle(.black)
                                .frame(width: 52, height: 52)
                                .background(scanManager.healProgress > 0.12 ? Color.mint : Color.white.opacity(0.25))
                                .clipShape(Circle())
                            Text("Fuse Patch")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .disabled(isFusing || scanManager.healProgress <= 0.12)
                }
                .padding(.bottom, 12)
            }
            .padding()
        }
    }

    // MARK: - Step 3: Before / After Comparison & Apply

    private var reviewView: some View {
        VStack(spacing: 0) {
            HStack {
                Text("3. Review Healed Patch")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                Picker("Compare", selection: $showingAfter) {
                    Text("Before").tag(false)
                    Text("After Heal").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 190)
            }
            .padding()

            SceneKitModelView(
                mesh: showingAfter ? (healedMesh ?? existingMesh) : existingMesh,
                pointCloud: showingAfter ? (healedCloud ?? existingCloud) : existingCloud,
                renderMode: .textured,
                healSphere: selectedRegion
            )

            HStack(spacing: 14) {
                Button {
                    startHealCapture()
                } label: {
                    Text("Retry Spot")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.white.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }

                Button {
                    applyHealedModel()
                } label: {
                    Text("Keep Healed Model")
                        .font(.headline)
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.mint)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }
            }
            .padding(16)
        }
    }

    // MARK: - Actions

    private func startHealCapture() {
        guard let region = selectedRegion else { return }
        let worldMap = store.loadWorldMap(for: metadata.id)
        step = .capturePatch
        scanManager.startSession(mode: .object, healRegion: region, initialWorldMap: worldMap)
    }

    private func finishHealCapture() {
        guard let region = selectedRegion, !isFusing else { return }
        isFusing = true
        Task {
            let payload = await scanManager.finishAndBuildPayload()
            scanManager.pauseSession()

            let decodedImages: [UUID: CGImage] = await Task.detached(priority: .userInitiated) {
                var map: [UUID: CGImage] = [:]
                for (id, data) in payload.keyframeImages {
                    if let ui = UIImage(data: data), let cg = ui.cgImage {
                        map[id] = cg
                    }
                }
                return map
            }.value

            let fused = await Task.detached(priority: .userInitiated) {
                HealFusionEngine.fuseHealPass(
                    existingMesh: existingMesh,
                    existingCloud: existingCloud,
                    healRegion: region,
                    newRawMesh: payload.rawMesh,
                    newCloud: payload.pointCloud,
                    newKeyframes: payload.keyframes,
                    newKeyframeImages: decodedImages
                )
            }.value

            healedMesh = fused.mesh
            healedCloud = fused.cloud
            showingAfter = true
            isFusing = false
            step = .reviewResult
        }
    }

    private func applyHealedModel() {
        guard let finalMesh = healedMesh, let finalCloud = healedCloud else { return }
        let thumb = MeshTexturer.renderThumbnail(mesh: finalMesh)
        if let updatedMeta = try? store.updateMesh(
            for: metadata.id,
            mesh: finalMesh,
            pointCloud: finalCloud,
            incrementHealPass: true,
            thumbnailData: thumb
        ) {
            onApplied(updatedMeta, finalMesh, finalCloud)
        }
        dismiss()
    }
}
