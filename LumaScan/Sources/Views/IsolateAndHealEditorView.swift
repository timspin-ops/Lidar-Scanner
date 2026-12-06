import SwiftUI
import UIKit

struct IsolateAndHealEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: ScanStore

    let metadata: ScanMetadata
    let pointCloud: PointCloudData
    let onSaved: (ScanMetadata, ScanMesh, UIImage?) -> Void

    @State private var baseMesh: ScanMesh
    @State private var previewMesh: ScanMesh
    @State private var previewTexture: UIImage?
    @State private var textureJPEGData: Data?
    @State private var options = IsolationOptions()
    @State private var autoHealCuts = true
    @State private var isProcessing = false
    @State private var statusMessage = "Tap Clean Subject to remove background & heal cuts"

    init(
        metadata: ScanMetadata,
        currentMesh: ScanMesh,
        pointCloud: PointCloudData,
        textureImage: UIImage?,
        onSaved: @escaping (ScanMetadata, ScanMesh, UIImage?) -> Void
    ) {
        self.metadata = metadata
        self.pointCloud = pointCloud
        self.onSaved = onSaved
        _baseMesh = State(initialValue: currentMesh)
        _previewMesh = State(initialValue: currentMesh)
        _previewTexture = State(initialValue: textureImage)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    SceneKitModelView(
                        mesh: previewMesh,
                        pointCloud: pointCloud,
                        renderMode: .textured,
                        textureImage: previewTexture
                    )
                    .frame(height: 290)

                    Text(statusMessage)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.75))
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.5))
                        .padding(12)
                }

                Form {
                    Section {
                        Button {
                            applyIsolationAndHealing()
                        } label: {
                            HStack {
                                Image(systemName: "scissors")
                                Text(isProcessing ? "Isolating & Re-Texturing…" : "Clean Subject & Heal Cuts")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                            .foregroundStyle(.black)
                            .padding(.vertical, 6)
                        }
                        .listRowBackground(Color.white)
                        .disabled(isProcessing)
                    }

                    Section("Remove Background") {
                        Toggle("Remove Floor", isOn: $options.removeFloor)
                        Toggle("Remove Walls & Doors", isOn: $options.removeWalls)
                        Toggle("Remove Ceiling", isOn: $options.removeCeiling)
                        Toggle("Remove Table / Desk", isOn: $options.removeTable)
                        Toggle("Vision AI Subject Detection", isOn: $options.useVisionSubjectDetection)
                        Toggle("Keep Main Object Only", isOn: $options.keepLargestComponentOnly)
                    }

                    Section("Cut Healing & Height Trim") {
                        Toggle("Auto-Fill & Heal Cuts / Holes", isOn: $autoHealCuts)
                        VStack(alignment: .leading) {
                            Text(String(format: "Floor Cut Height: +%.1f cm", options.floorOffsetMeters * 100))
                                .font(.caption)
                            Slider(value: $options.floorOffsetMeters, in: -0.04...0.12, step: 0.005)
                        }
                    }

                    Section {
                        Button("Reset to Raw Unedited Scan", role: .destructive) {
                            if let raw = try? store.restoreOriginalMesh(for: metadata.id) {
                                baseMesh = raw
                                previewMesh = raw
                                previewTexture = store.loadTextureImage(for: metadata.id)
                                textureJPEGData = nil
                                statusMessage = "Restored original scan"
                            }
                        }
                    }
                }
            }
            .navigationTitle("Isolate & Heal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveResult() }
                        .fontWeight(.bold)
                        .disabled(isProcessing)
                }
            }
        }
    }

    private func applyIsolationAndHealing() {
        isProcessing = true
        let source = (try? store.restoreOriginalMesh(for: metadata.id)) ?? baseMesh
        let opts = options
        let heal = autoHealCuts
        let anchor = metadata.targetAnchorPosition
        let cloud = pointCloud
        let isDark = metadata.isDarkScan ?? false

        let keyframes = store.loadKeyframes(for: metadata.id)
        let depthMaps = store.loadKeyframeDepths(for: metadata.id, keyframes: keyframes)
        var images: [UUID: CGImage] = [:]
        for kf in keyframes {
            if let ui = store.loadKeyframeImage(scanID: metadata.id, filename: kf.imageFilename),
               let cg = ui.cgImage {
                images[kf.id] = cg
            }
        }

        Task.detached(priority: .userInitiated) {
            let iso = ObjectIsolator.isolate(
                mesh: source,
                options: opts,
                targetAnchor: anchor,
                keyframes: keyframes,
                keyframeImages: images
            )
            var finalMesh = iso.mesh
            var healReport = HealingReport(holesFound: 0, holesFilled: 0, addedTriangles: 0, remainingBoundaryEdges: 0)
            if heal && !finalMesh.isEmpty {
                let healed = MeshHealer.healCutsAndHoles(mesh: finalMesh)
                finalMesh = healed.mesh
                healReport = healed.report
            }

            let baked = UVTextureBaker.unwrapAndBake(
                mesh: finalMesh,
                keyframes: keyframes,
                imagesByID: images,
                depthMapsByID: depthMaps,
                fallbackCloud: cloud,
                atlasSize: 2048,
                isDarkScan: isDark
            )

            await MainActor.run {
                if !baked.mesh.isEmpty {
                    previewMesh = baked.mesh
                    textureJPEGData = baked.textureJPEG
                    previewTexture = baked.textureJPEG.flatMap { UIImage(data: $0) }
                    statusMessage = "Removed \(iso.removedTriangleCount) bg tris · Healed \(healReport.holesFilled) cuts"
                } else {
                    statusMessage = "Cut settings were too aggressive — adjust toggles"
                }
                isProcessing = false
            }
        }
    }

    private func saveResult() {
        let thumb = MeshTexturer.renderThumbnail(mesh: previewMesh, textureImage: previewTexture)
        if let updatedMeta = try? store.updateMesh(
            for: metadata.id,
            mesh: previewMesh,
            isIsolated: true,
            hasHealedCuts: autoHealCuts,
            textureData: textureJPEGData,
            thumbnailData: thumb
        ) {
            onSaved(updatedMeta, previewMesh, previewTexture)
        }
        dismiss()
    }
}
