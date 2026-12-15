import SwiftUI
import UIKit

struct ProcessingView: View {
    @EnvironmentObject private var store: ScanStore
    @EnvironmentObject private var preferences: ScanPreferences
    let payload: CapturedScanPayload
    let onComplete: (ScanMetadata) -> Void
    let onCancel: () -> Void

    @State private var currentStep = 0
    @State private var errorMessage: String?
    @State private var hasStarted = false

    private var stepLabels: [String] {
        [
            "Extracting TSDF volumetric surface",
            "Optimizing curvature-adaptive mesh",
            payload.isDarkScan ? "Shading studio clay geometry" : "Baking 2K occlusion-aware UV texture",
            "Saving scan & studio preview"
        ]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 28) {
                Spacer()

                ZStack {
                    Circle()
                        .stroke(Color.white.opacity(0.10), lineWidth: 2)
                        .frame(width: 84, height: 84)
                    ProgressView()
                        .scaleEffect(1.35)
                        .tint(.white)
                }

                VStack(spacing: 6) {
                    Text("RECONSTRUCTING 3D MODEL")
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .tracking(1.4)
                        .foregroundStyle(.white)
                    Text("\(payload.rawMesh.triangles.count) raw tris · \(payload.keyframes.count) keyframes")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.5))
                }

                VStack(alignment: .leading, spacing: 14) {
                    ForEach(stepLabels.indices, id: \.self) { idx in
                        HStack(spacing: 12) {
                            Image(systemName: iconName(for: idx))
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(iconColor(for: idx))
                                .frame(width: 20)
                            Text(stepLabels[idx])
                                .font(.system(size: 14, weight: idx == currentStep ? .semibold : .regular))
                                .foregroundStyle(idx <= currentStep ? .white : .white.opacity(0.35))
                            Spacer()
                        }
                    }
                }
                .padding(20)
                .background(Color(red: 0.075, green: 0.075, blue: 0.085))
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(Color.white.opacity(0.10), lineWidth: 0.5)
                )
                .padding(.horizontal, 24)

                if let errorMessage {
                    VStack(spacing: 12) {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                        Button("Close") { onCancel() }
                            .buttonStyle(.bordered)
                    }
                }

                Spacer()
            }
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .task { await runPipeline() }
    }

    private func iconName(for idx: Int) -> String {
        if idx < currentStep { return "checkmark.circle.fill" }
        if idx == currentStep { return "circle.dotted" }
        return "circle"
    }

    private func iconColor(for idx: Int) -> Color {
        if idx < currentStep { return .green }
        if idx == currentStep { return Color(red: 0.96, green: 0.72, blue: 0.18) }
        return .white.opacity(0.22)
    }

    private func runPipeline() async {
        guard !hasStarted else { return }
        hasStarted = true

        do {
            currentStep = 0
            let rawMesh = payload.rawMesh
            let cloud = payload.pointCloud
            let keyframes = payload.keyframes
            let kfImagesData = payload.keyframeImages
            let kfDepthsData = payload.keyframeDepths
            let planes = payload.detectedPlanes
            let mode = payload.mode
            let isDark = payload.isDarkScan

            // 1. Isolate drawn object region (if specified) or snap room planes + QEM simplify
            currentStep = 1
            let targetMaxTris = preferences.detailPreset.targetMaxTriangles
            let maxError = preferences.detailPreset.maxGeometricError
            let anchorPos = payload.targetAnchorPosition
            let focusMin = payload.drawnFocusMin
            let focusMax = payload.drawnFocusMax

            let decoded: (images: [UUID: CGImage], depths: [UUID: KeyframeDepthMap]) = await Task.detached(priority: .userInitiated) {
                var imgMap: [UUID: CGImage] = [:]
                for (id, data) in kfImagesData {
                    if let ui = UIImage(data: data), let cg = ui.cgImage {
                        imgMap[id] = cg
                    }
                }
                var depthMap: [UUID: KeyframeDepthMap] = [:]
                for (id, dData) in kfDepthsData {
                    if let dm = KeyframeDepthMap.decodeBinary(dData) {
                        depthMap[id] = dm
                    }
                }
                return (imgMap, depthMap)
            }.value

            let adaptedMesh: ScanMesh = await Task.detached(priority: .userInitiated) {
                var prepared = rawMesh
                if mode == .object, !prepared.isEmpty, let bMin = focusMin, let bMax = focusMax {
                    let isoOpts = IsolationOptions(
                        removeFloor: true,
                        removeWalls: true,
                        removeCeiling: true,
                        removeTable: true,
                        useVisionSubjectDetection: true,
                        keepLargestComponentOnly: true,
                        floorOffsetMeters: 0.012,
                        cropBoundsMin: bMin,
                        cropBoundsMax: bMax
                    )
                    let iso = ObjectIsolator.isolate(
                        mesh: prepared,
                        options: isoOpts,
                        targetAnchor: anchorPos,
                        keyframes: keyframes,
                        keyframeImages: decoded.images
                    )
                    if iso.mesh.triangles.count >= 30 {
                        prepared = iso.mesh
                    }
                }
                if mode == .space && !prepared.isEmpty {
                    AdaptiveMeshSimplifier.snapArchitecturalPlanes(&prepared, planes: planes, strength: 0.85)
                    AdaptiveMeshSimplifier.flattenPlanarRegions(&prepared, strength: 0.72)
                    prepared.recomputeVertexNormals()
                }
                return AdaptiveMeshSimplifier.simplify(
                    prepared,
                    targetMaxTriangles: targetMaxTris,
                    maxGeometricError: maxError,
                    preserveBoundary: false
                )
            }.value
            guard !Task.isCancelled else { return }

            // 2. Bake UV texture atlas
            currentStep = 2

            // 3. Unwrap planar UV charts & bake occlusion-aware UV photo skin
            let atlasSize = preferences.texturePreset.atlasSize
            let maxDim = preferences.texturePreset.maxKeyframeDimension
            let baked: BakedTextureResult = await Task.detached(priority: .userInitiated) {
                UVTextureBaker.unwrapAndBake(
                    mesh: adaptedMesh,
                    keyframes: keyframes,
                    imagesByID: decoded.images,
                    depthMapsByID: decoded.depths,
                    fallbackCloud: cloud,
                    atlasSize: atlasSize,
                    maxKeyframeDimension: maxDim,
                    isDarkScan: isDark
                )
            }.value

            // 4. Render thumbnail with baked texture & save cleanly
            currentStep = 3
            let textureUIImage = baked.textureJPEG.flatMap { UIImage(data: $0) }
            let thumbData = MeshTexturer.renderThumbnail(mesh: baked.mesh, textureImage: textureUIImage)
            let bounds = baked.mesh.boundingBox()
            let now = Date()

            let prefix: String
            switch mode {
            case .object: prefix = "Object"
            case .space: prefix = "Room"
            case .night: prefix = "Night Scan"
            }

            let customTitle = payload.customScanName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let finalName = customTitle.isEmpty
                ? "\(prefix) \(now.formatted(date: .omitted, time: .shortened))"
                : customTitle

            let metadata = ScanMetadata(
                id: payload.scanID,
                name: finalName,
                createdAt: now,
                updatedAt: now,
                mode: mode,
                vertexCount: baked.mesh.vertices.count,
                triangleCount: baked.mesh.triangles.count,
                pointCount: cloud.count,
                coverageScore: payload.coverageScore,
                boundingBoxMin: bounds.min,
                boundingBoxMax: bounds.max,
                targetAnchorPosition: payload.targetAnchorPosition,
                isIsolated: (payload.drawnFocusMin != nil),
                hasHealedCuts: false,
                healPassCount: 0,
                hasWorldMap: payload.worldMap != nil,
                hasTextureAtlas: baked.textureJPEG != nil,
                isDarkScan: isDark,
                hasNativeUSDZ: false,
                captureEngine: mode == .object ? "Fast LiDAR" : "LiDAR TSDF"
            )

            guard !Task.isCancelled else { return }
            try store.saveNewScan(
                metadata: metadata,
                mesh: baked.mesh,
                pointCloud: cloud,
                keyframes: keyframes,
                keyframeImages: kfImagesData,
                keyframeDepths: kfDepthsData,
                worldMap: payload.worldMap,
                textureData: baked.textureJPEG,
                thumbnailData: thumbData
            )

            onComplete(metadata)
        } catch {
            errorMessage = "Could not process scan: \(error.localizedDescription)"
        }
    }
}
