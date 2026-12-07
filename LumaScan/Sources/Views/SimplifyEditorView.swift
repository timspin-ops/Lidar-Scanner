import SwiftUI
import UIKit

struct SimplifyEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: ScanStore
    @EnvironmentObject private var preferences: ScanPreferences

    let metadata: ScanMetadata
    let pointCloud: PointCloudData
    let baseTexture: UIImage?
    let onSaved: (ScanMetadata, ScanMesh, UIImage?) -> Void

    @State private var baseMesh: ScanMesh
    @State private var previewMesh: ScanMesh
    @State private var previewTexture: UIImage?
    @State private var textureJPEGData: Data?

    @State private var options = SimplifyOptions()
    @State private var renderMode: ScanViewRenderMode = .wireframe
    @State private var showBefore = false
    @State private var isProcessing = false
    @State private var statusText = "Flatten walls & simplify smooth planes while keeping detail"

    init(
        metadata: ScanMetadata,
        currentMesh: ScanMesh,
        pointCloud: PointCloudData,
        textureImage: UIImage?,
        onSaved: @escaping (ScanMetadata, ScanMesh, UIImage?) -> Void
    ) {
        self.metadata = metadata
        self.pointCloud = pointCloud
        self.baseTexture = textureImage
        self.onSaved = onSaved
        _baseMesh = State(initialValue: currentMesh)
        _previewMesh = State(initialValue: currentMesh)
        _previewTexture = State(initialValue: textureImage)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack(alignment: .top) {
                    SceneKitModelView(
                        mesh: showBefore ? baseMesh : previewMesh,
                        pointCloud: pointCloud,
                        renderMode: renderMode,
                        textureImage: showBefore ? baseTexture : previewTexture
                    )
                    .frame(height: 295)

                    VStack(spacing: 6) {
                        HStack {
                            Picker("Preview Mode", selection: $renderMode) {
                                Text("Wire").tag(ScanViewRenderMode.wireframe)
                                Text("Textured").tag(ScanViewRenderMode.textured)
                                Text("Clay").tag(ScanViewRenderMode.clay)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 210)

                            Spacer()

                            Picker("Compare", selection: $showBefore) {
                                Text("After").tag(false)
                                Text("Before").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 130)
                        }

                        Text(statusText)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.76))
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.5))
                    }
                    .padding(10)
                }

                Form {
                    Section {
                        HStack(spacing: 8) {
                            presetPill(title: "Light", reduction: 0.30, flatten: 0.65, protect: 0.92)
                            presetPill(title: "Balanced", reduction: 0.50, flatten: 0.85, protect: 0.85)
                            presetPill(title: "Ultra Clean", reduction: 0.72, flatten: 0.95, protect: 0.75)
                        }
                        .listRowBackground(Color.clear)

                        Button {
                            runCleanAndSimplify()
                        } label: {
                            HStack {
                                Image(systemName: "square.3.layers.3d.down.right")
                                Text(isProcessing ? "Flattening & Re-Baking UV…" : "Run Flatten & Simplify")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                            .foregroundStyle(.black)
                            .padding(.vertical, 6)
                        }
                        .listRowBackground(Color.white)
                        .disabled(isProcessing)
                    }

                    Section("Surface Cleaning") {
                        Toggle("Flatten Walls, Floors & Flat Surfaces", isOn: $options.flattenPlanarSurfaces)
                        if options.flattenPlanarSurfaces {
                            VStack(alignment: .leading) {
                                Text("Flatten Strength: \(Int((options.flattenStrength * 100).rounded()))%")
                                    .font(.caption)
                                Slider(value: $options.flattenStrength, in: 0.2...1.0, step: 0.05)
                            }
                        }
                        Toggle("Smooth LiDAR Micro-Ripples", isOn: $options.smoothMicroRipples)
                    }

                    Section("Adaptive Complexity") {
                        VStack(alignment: .leading) {
                            Text("Target Reduction: \(Int((options.targetReductionRatio * 100).rounded()))%")
                                .font(.caption)
                            Slider(value: $options.targetReductionRatio, in: 0.15...0.82, step: 0.05)
                        }
                        VStack(alignment: .leading) {
                            Text("Detail Protection: \(Int((options.detailPreservation * 100).rounded()))%")
                                .font(.caption)
                            Slider(value: $options.detailPreservation, in: 0.45...1.0, step: 0.05)
                        }
                    }

                    Section {
                        Button("Reset to Raw Unedited Scan", role: .destructive) {
                            if let raw = try? store.restoreOriginalMesh(for: metadata.id) {
                                baseMesh = raw
                                previewMesh = raw
                                previewTexture = store.loadTextureImage(for: metadata.id)
                                textureJPEGData = nil
                                statusText = "Restored original scan (\(raw.triangles.count / 1000)k tris)"
                            }
                        }
                    }
                }
            }
            .navigationTitle("Flatten & Simplify")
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

    private func presetPill(title: String, reduction: Float, flatten: Float, protect: Float) -> some View {
        let isActive = abs(options.targetReductionRatio - reduction) < 0.04
        return Button {
            options.flattenPlanarSurfaces = true
            options.smoothMicroRipples = true
            options.targetReductionRatio = reduction
            options.flattenStrength = flatten
            options.detailPreservation = protect
        } label: {
            Text(title)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(isActive ? .black : .white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(isActive ? Color(red: 0.96, green: 0.72, blue: 0.18) : Color(red: 0.14, green: 0.14, blue: 0.16))
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private func runCleanAndSimplify() {
        isProcessing = true
        let source = baseMesh
        let opts = options
        let cloud = pointCloud
        let isDark = metadata.isDarkScan ?? false
        let atlasSize = preferences.texturePreset.atlasSize
        let maxDim = preferences.texturePreset.maxKeyframeDimension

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
            let result = AdaptiveMeshSimplifier.cleanAndSimplify(source, options: opts)
            let baked = UVTextureBaker.unwrapAndBake(
                mesh: result.mesh,
                keyframes: keyframes,
                imagesByID: images,
                depthMapsByID: depthMaps,
                fallbackCloud: cloud,
                atlasSize: atlasSize,
                maxKeyframeDimension: maxDim,
                isDarkScan: isDark
            )

            await MainActor.run {
                if !baked.mesh.isEmpty {
                    previewMesh = baked.mesh
                    textureJPEGData = baked.textureJPEG
                    previewTexture = baked.textureJPEG.flatMap { UIImage(data: $0) }
                    showBefore = false
                    let pct = result.report.originalTriangles > 0
                        ? Int((Float(result.report.originalTriangles - baked.mesh.triangles.count) / Float(result.report.originalTriangles) * 100).rounded())
                        : 0
                    statusText = "\(result.report.originalTriangles / 1000)k → \(baked.mesh.triangles.count / 1000)k tris (-\(max(0, pct))%) · \(result.report.flatRegionsFlattened) flat zones"
                } else {
                    statusText = "Could not simplify — try Light preset"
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
            textureData: textureJPEGData,
            thumbnailData: thumb
        ) {
            onSaved(updatedMeta, previewMesh, previewTexture)
        }
        dismiss()
    }
}
