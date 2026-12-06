import SwiftUI
import UIKit

struct ProcessingView: View {
    @EnvironmentObject private var store: ScanStore
    let payload: CapturedScanPayload
    let onComplete: (ScanMetadata) -> Void
    let onCancel: () -> Void

    @State private var currentStep = 0
    @State private var errorMessage: String?

    private let stepLabels = [
        "Welding LiDAR geometry seams",
        "Filtering point cloud noise",
        "Projecting sharp RGB textures",
        "Detecting & isolating subject",
        "Healing background & floor cuts"
    ]

    var body: some View {
        ZStack {
            Color(red: 0.043, green: 0.059, blue: 0.090)
                .ignoresSafeArea()

            VStack(spacing: 26) {
                Spacer()

                ZStack {
                    Circle()
                        .stroke(Color.cyan.opacity(0.22), lineWidth: 8)
                        .frame(width: 96, height: 96)
                    ProgressView()
                        .scaleEffect(1.6)
                        .tint(.cyan)
                }

                VStack(spacing: 6) {
                    Text("Building Your 3D Model")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                    Text("All processing happens privately on your iPhone")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.62))
                }

                VStack(alignment: .leading, spacing: 14) {
                    ForEach(stepLabels.indices, id: \.self) { idx in
                        HStack(spacing: 12) {
                            Image(systemName: iconName(for: idx))
                                .foregroundStyle(iconColor(for: idx))
                                .frame(width: 22)
                            Text(stepLabels[idx])
                                .font(.subheadline.weight(idx == currentStep ? .semibold : .regular))
                                .foregroundStyle(idx <= currentStep ? .white : .white.opacity(0.42))
                            Spacer()
                        }
                    }
                }
                .padding(20)
                .background(Color.white.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .padding(.horizontal, 24)

                if let errorMessage {
                    VStack(spacing: 12) {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                        Button("Close") { onCancel() }
                            .buttonStyle(.borderedProminent)
                    }
                }

                Spacer()
            }
        }
        .task {
            await runPipeline()
        }
    }

    private func iconName(for idx: Int) -> String {
        if idx < currentStep { return "checkmark.circle.fill" }
        if idx == currentStep { return "circle.dotted" }
        return "circle"
    }

    private func iconColor(for idx: Int) -> Color {
        if idx < currentStep { return .mint }
        if idx == currentStep { return .cyan }
        return .white.opacity(0.25)
    }

    private func runPipeline() async {
        do {
            currentStep = 1
            var workingMesh = payload.rawMesh
            let cloud = payload.pointCloud
            let keyframes = payload.keyframes
            let kfImagesData = payload.keyframeImages

            currentStep = 2
            let decodedImages: [UUID: CGImage] = await Task.detached(priority: .userInitiated) {
                var map: [UUID: CGImage] = [:]
                for (id, data) in kfImagesData {
                    if let ui = UIImage(data: data), let cg = ui.cgImage {
                        map[id] = cg
                    }
                }
                return map
            }.value

            workingMesh = await Task.detached(priority: .userInitiated) {
                var m = workingMesh
                MeshTexturer.colorizeMesh(
                    &m,
                    keyframes: keyframes,
                    imagesByID: decodedImages,
                    fallbackCloud: cloud
                )
                return m
            }.value

            var isIsolated = false
            var hasHealedCuts = false

            if payload.mode == .object {
                currentStep = 3
                let isoRes = await Task.detached(priority: .userInitiated) {
                    ObjectIsolator.isolate(
                        mesh: workingMesh,
                        options: IsolationOptions(),
                        targetAnchor: payload.targetAnchorPosition,
                        keyframes: keyframes,
                        keyframeImages: decodedImages
                    )
                }.value

                if !isoRes.mesh.isEmpty {
                    workingMesh = isoRes.mesh
                    isIsolated = true
                }

                currentStep = 4
                let healedRes = await Task.detached(priority: .userInitiated) {
                    MeshHealer.healCutsAndHoles(mesh: workingMesh)
                }.value
                workingMesh = healedRes.mesh
                hasHealedCuts = healedRes.report.holesFilled > 0
            } else {
                currentStep = 4
            }

            currentStep = 5
            let thumbData = MeshTexturer.renderThumbnail(mesh: workingMesh)
            let bounds = workingMesh.boundingBox()
            let now = Date()
            let defaultName = payload.mode == .object
                ? "Object Scan \(now.formatted(date: .omitted, time: .shortened))"
                : "Room Scan \(now.formatted(date: .omitted, time: .shortened))"

            let metadata = ScanMetadata(
                id: UUID(),
                name: defaultName,
                createdAt: now,
                updatedAt: now,
                mode: payload.mode,
                vertexCount: workingMesh.vertices.count,
                triangleCount: workingMesh.triangles.count,
                pointCount: cloud.count,
                coverageScore: payload.coverageScore,
                boundingBoxMin: bounds.min,
                boundingBoxMax: bounds.max,
                targetAnchorPosition: payload.targetAnchorPosition,
                isIsolated: isIsolated,
                hasHealedCuts: hasHealedCuts,
                healPassCount: 0,
                hasWorldMap: payload.worldMap != nil
            )

            try store.saveNewScan(
                metadata: metadata,
                mesh: workingMesh,
                pointCloud: cloud,
                keyframes: keyframes,
                keyframeImages: kfImagesData,
                worldMap: payload.worldMap,
                thumbnailData: thumbData
            )

            onComplete(metadata)
        } catch {
            errorMessage = "Could not process scan: \(error.localizedDescription)"
        }
    }
}
