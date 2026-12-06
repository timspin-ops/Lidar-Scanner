import SwiftUI
import UIKit

struct HealRescanView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: ScanStore

    let metadata: ScanMetadata
    let existingMesh: ScanMesh
    let existingCloud: PointCloudData
    let existingTexture: UIImage?
    let onApplied: (ScanMetadata, ScanMesh, PointCloudData, UIImage?) -> Void

    private enum HealStep {
        case pickSpot
        case capturePatch
        case reviewResult
    }

    @StateObject private var scanManager = LiDARScanManager()
    @StateObject private var nightVision = NightVisionLiDARManager()
    @State private var step: HealStep = .pickSpot
    @State private var selectedRegion: HealRegion?
    @State private var radiusMeters: Float = 0.22
    @State private var hotspots: [HealRegion] = []

    @State private var healedMesh: ScanMesh?
    @State private var healedCloud: PointCloudData?
    @State private var healedTexture: UIImage?
    @State private var healedTextureJPEG: Data?
    @State private var newPayload: CapturedScanPayload?
    @State private var showingAfter = true
    @State private var isFusing = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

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
            UIApplication.shared.isIdleTimerDisabled = true
            hotspots = existingMesh.lowConfidenceHotspots(maxCount: 4)
            if selectedRegion == nil, let first = hotspots.first {
                selectedRegion = HealRegion(center: first.center, radius: radiusMeters)
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            scanManager.pauseSession()
        }
    }

    // MARK: - Step 1: Pick Weak / Blurry Spot

    private var pickSpotView: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Cancel") { dismiss() }
                    .foregroundStyle(.white.opacity(0.75))
                Spacer()
                Text("SELECT PATCH")
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                Spacer()
                Text("1/3")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.5))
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
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.75))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.5))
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
                            .foregroundStyle(Color(red: 0.96, green: 0.72, blue: 0.18))
                    }
                    Slider(value: $radiusMeters, in: 0.10...0.45, step: 0.02)
                        .tint(.white)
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
                            .fontWeight(.semibold)
                    }
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(selectedRegion != nil ? Color.white : Color.white.opacity(0.2))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .disabled(selectedRegion == nil)
            }
            .padding(16)
            .background(Color(red: 0.06, green: 0.06, blue: 0.07))
        }
    }

    // MARK: - Step 2: Relocalize & Rescan Target Patch

    private var capturePatchView: some View {
        ZStack {
            ARMetalViewRepresentable(manager: scanManager, nightVision: nightVision)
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
                            .frame(width: 36, height: 36)
                            .background(Color.black.opacity(0.72))
                            .clipShape(Circle())
                    }

                    Spacer()

                    Text(scanManager.isRelocalized ? "ALIGNED · SWEEP GREEN SPHERE" : "ALIGNING WITH SCAN…")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(scanManager.isRelocalized ? Color.green.opacity(0.75) : Color.orange.opacity(0.8))
                        .clipShape(Capsule())

                    Spacer()
                    Spacer().frame(width: 36)
                }

                Text(scanManager.coaching.guidanceHint)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.72))
                    .clipShape(Capsule())

                Spacer()

                VStack(spacing: 8) {
                    ProgressView(value: Double(scanManager.healProgress))
                        .tint(.green)
                        .frame(width: 210)
                    Text("PATCH DETAIL: \(Int((scanManager.healProgress * 100).rounded()))%")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                }
                .padding(12)
                .background(Color.black.opacity(0.72))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.14), lineWidth: 0.5))

                HStack(spacing: 32) {
                    Button {
                        scanManager.setRecording(!scanManager.isRecording)
                    } label: {
                        ZStack {
                            Circle()
                                .strokeBorder(.white, lineWidth: 3)
                                .frame(width: 72, height: 72)
                            if scanManager.isRecording {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(Color.red)
                                    .frame(width: 26, height: 26)
                            } else {
                                Circle()
                                    .fill(Color.white)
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
                                .frame(width: 48, height: 48)
                                .background(scanManager.healProgress > 0.12 ? Color.white : Color.white.opacity(0.25))
                                .clipShape(Circle())
                            Text("Fuse")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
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
                Text("REVIEW HEAL")
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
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
                textureImage: showingAfter ? (healedTexture ?? existingTexture) : existingTexture,
                healSphere: selectedRegion
            )

            HStack(spacing: 12) {
                Button {
                    startHealCapture()
                } label: {
                    Text("Retry Spot")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color(red: 0.12, green: 0.12, blue: 0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }

                Button {
                    applyHealedModel()
                } label: {
                    Text("Keep Healed")
                        .font(.headline)
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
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
        scanManager.startSession(mode: .object, isDarkScan: false, healRegion: region, initialWorldMap: worldMap)
    }

    private func finishHealCapture() {
        guard let region = selectedRegion, !isFusing else { return }
        isFusing = true
        Task {
            let payload = await scanManager.finishAndBuildPayload()
            scanManager.pauseSession()
            newPayload = payload

            let oldKFs = store.loadKeyframes(for: metadata.id)
            let oldDepths = store.loadKeyframeDepths(for: metadata.id, keyframes: oldKFs)
            var oldImgs: [UUID: CGImage] = [:]
            for kf in oldKFs {
                if let ui = store.loadKeyframeImage(scanID: metadata.id, filename: kf.imageFilename),
                   let cg = ui.cgImage {
                    oldImgs[kf.id] = cg
                }
            }

            let decodedNew: (images: [UUID: CGImage], depths: [UUID: KeyframeDepthMap]) = await Task.detached(priority: .userInitiated) {
                var imgMap: [UUID: CGImage] = [:]
                for (id, data) in payload.keyframeImages {
                    if let ui = UIImage(data: data), let cg = ui.cgImage {
                        imgMap[id] = cg
                    }
                }
                var depthMap: [UUID: KeyframeDepthMap] = [:]
                for (id, dData) in payload.keyframeDepths {
                    if let dm = KeyframeDepthMap.decodeBinary(dData) {
                        depthMap[id] = dm
                    }
                }
                return (imgMap, depthMap)
            }.value

            let fusedResult: (mesh: ScanMesh, cloud: PointCloudData, texJPEG: Data?) = await Task.detached(priority: .userInitiated) {
                let fused = HealFusionEngine.fuseHealPass(
                    existingMesh: existingMesh,
                    existingCloud: existingCloud,
                    healRegion: region,
                    newRawMesh: payload.rawMesh,
                    newCloud: payload.pointCloud,
                    newKeyframes: payload.keyframes,
                    newKeyframeImages: decodedNew.images
                )

                var combinedImgs = oldImgs
                for (k, v) in decodedNew.images { combinedImgs[k] = v }
                var combinedDepths = oldDepths
                for (k, v) in decodedNew.depths { combinedDepths[k] = v }
                let combinedKFs = oldKFs + payload.keyframes

                let baked = UVTextureBaker.unwrapAndBake(
                    mesh: fused.mesh,
                    keyframes: combinedKFs,
                    imagesByID: combinedImgs,
                    depthMapsByID: combinedDepths,
                    fallbackCloud: fused.cloud,
                    atlasSize: 2048,
                    isDarkScan: false
                )
                return (baked.mesh, fused.cloud, baked.textureJPEG)
            }.value

            healedMesh = fusedResult.mesh
            healedCloud = fusedResult.cloud
            healedTextureJPEG = fusedResult.texJPEG
            healedTexture = fusedResult.texJPEG.flatMap { UIImage(data: $0) }
            showingAfter = true
            isFusing = false
            step = .reviewResult
        }
    }

    private func applyHealedModel() {
        guard let finalMesh = healedMesh, let finalCloud = healedCloud else { return }
        let thumb = MeshTexturer.renderThumbnail(mesh: finalMesh, textureImage: healedTexture)
        if let updatedMeta = try? store.updateMesh(
            for: metadata.id,
            mesh: finalMesh,
            pointCloud: finalCloud,
            incrementHealPass: true,
            additionalKeyframes: newPayload?.keyframes ?? [],
            additionalKeyframeImages: newPayload?.keyframeImages ?? [:],
            additionalKeyframeDepths: newPayload?.keyframeDepths ?? [:],
            textureData: healedTextureJPEG,
            thumbnailData: thumb
        ) {
            onApplied(updatedMeta, finalMesh, finalCloud, healedTexture)
        }
        dismiss()
    }
}
