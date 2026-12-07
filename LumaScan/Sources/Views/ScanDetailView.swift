import SwiftUI
import UIKit

struct ScanDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: ScanStore
    @EnvironmentObject private var preferences: ScanPreferences
    @State var metadata: ScanMetadata

    @StateObject private var cameraController = ViewerCameraController()

    @State private var mesh = ScanMesh()
    @State private var pointCloud = PointCloudData()
    @State private var textureImage: UIImage?
    @State private var nativeUSDZURL: URL?
    @State private var renderMode: ScanViewRenderMode = .textured
    @State private var showIsolateEditor = false
    @State private var showSimplifyEditor = false
    @State private var showHealRescan = false
    @State private var showExportSheet = false
    @State private var showUVSkinSheet = false
    @State private var showDeleteConfirm = false
    @State private var isPreparingAR = false
    @State private var arPreviewURL: URL?
    @State private var shareURL: URL?
    @State private var exportError: String?

    init(initialMetadata: ScanMetadata) {
        _metadata = State(initialValue: initialMetadata)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                Picker("View Mode", selection: $renderMode) {
                    ForEach(ScanViewRenderMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)

                ZStack {
                    SceneKitModelView(
                        mesh: mesh,
                        pointCloud: pointCloud,
                        renderMode: renderMode,
                        textureImage: textureImage,
                        sourceUSDZURL: nativeUSDZURL,
                        cameraController: cameraController
                    )

                    // Top-left & top-right camera controls
                    VStack {
                        HStack(alignment: .top) {
                            Text("1-finger rotate · 2-finger move · pinch zoom in")
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.65))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color.black.opacity(0.65))
                                .clipShape(Capsule())

                            Spacer()

                            HStack(spacing: 6) {
                                Picker("Nav", selection: $cameraController.mode) {
                                    ForEach(ViewerNavigationMode.allCases) { m in
                                        Text(m.rawValue).tag(m)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .frame(width: 112)

                                Button {
                                    cameraController.resetView()
                                } label: {
                                    Image(systemName: "scope")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 32, height: 32)
                                        .background(Color.black.opacity(0.75))
                                        .clipShape(Circle())
                                        .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.5))
                                }
                                .accessibilityLabel("Reset View")
                            }
                        }
                        Spacer()

                        // Bottom viewport row: Stats badge left, Fly Pad + UV Skin right
                        HStack(alignment: .bottom) {
                            statsBadge
                            Spacer()
                            VStack(alignment: .trailing, spacing: 8) {
                                if cameraController.mode == .fly {
                                    flyPadControls
                                }
                                if textureImage != nil {
                                    Button {
                                        showUVSkinSheet = true
                                    } label: {
                                        Label("UV Skin", systemImage: "photo.on.rectangle")
                                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 7)
                                            .background(Color.black.opacity(0.75))
                                            .clipShape(RoundedRectangle(cornerRadius: 9))
                                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.white.opacity(0.18), lineWidth: 0.5))
                                    }
                                }
                            }
                        }
                    }
                    .padding(12)

                    if isPreparingAR {
                        ZStack {
                            Color.black.opacity(0.55)
                            VStack(spacing: 10) {
                                ProgressView().tint(.white)
                                Text("PREPARING AR MODEL…")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.white)
                            }
                            .padding(20)
                            .background(Color(red: 0.08, green: 0.08, blue: 0.09))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                    }
                }

                actionDock
            }
        }
        .navigationTitle(metadata.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.red)
                }
            }
        }
        .onAppear { reloadGeometry() }
        .confirmationDialog("Delete This Scan?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("Delete Model", role: .destructive) {
                store.deleteScan(metadata.id)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $showUVSkinSheet) {
            if let tex = textureImage {
                NavigationStack {
                    ZStack {
                        Color.black.ignoresSafeArea()
                        VStack(spacing: 12) {
                            Image(uiImage: tex)
                                .resizable()
                                .scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.15), lineWidth: 0.5))
                                .padding()
                            Text("\(Int(tex.size.width)) × \(Int(tex.size.height)) px Baked Photo UV Skin")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                    }
                    .navigationTitle("UV Photo Skin")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showUVSkinSheet = false }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showIsolateEditor) {
            IsolateAndHealEditorView(
                metadata: metadata,
                currentMesh: mesh,
                pointCloud: pointCloud,
                textureImage: textureImage
            ) { updatedMeta, updatedMesh, updatedTex in
                self.metadata = updatedMeta
                self.mesh = updatedMesh
                self.textureImage = updatedTex
                self.nativeUSDZURL = nil
            }
        }
        .sheet(isPresented: $showSimplifyEditor) {
            SimplifyEditorView(
                metadata: metadata,
                currentMesh: mesh,
                pointCloud: pointCloud,
                textureImage: textureImage
            ) { updatedMeta, updatedMesh, updatedTex in
                self.metadata = updatedMeta
                self.mesh = updatedMesh
                self.textureImage = updatedTex
                self.nativeUSDZURL = nil
            }
            .environmentObject(store)
            .environmentObject(preferences)
        }
        .fullScreenCover(isPresented: $showHealRescan) {
            HealRescanView(
                metadata: metadata,
                existingMesh: mesh,
                existingCloud: pointCloud,
                existingTexture: textureImage
            ) { updatedMeta, updatedMesh, updatedCloud, updatedTex in
                self.metadata = updatedMeta
                self.mesh = updatedMesh
                self.pointCloud = updatedCloud
                self.textureImage = updatedTex
                self.nativeUSDZURL = nil
            }
        }
        .confirmationDialog("Export 3D File", isPresented: $showExportSheet, titleVisibility: .visible) {
            ForEach(ExportFormat.allCases) { fmt in
                Button("\(fmt.rawValue) — \(fmt.subtitle)") {
                    exportFile(format: fmt)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .fullScreenCover(item: Binding(
            get: { arPreviewURL.map { URLWrapper(url: $0) } },
            set: { if $0 == nil { arPreviewURL = nil } }
        )) { item in
            QuickLookPreview(url: item.url)
                .ignoresSafeArea()
        }
        .sheet(item: Binding(
            get: { shareURL.map { URLWrapper(url: $0) } },
            set: { if $0 == nil { shareURL = nil } }
        )) { item in
            ShareSheet(items: [item.url])
        }
        .alert("Export Error", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
    }

    private var flyPadControls: some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                flyBtn(icon: "arrow.up", action: { cameraController.move(forward: 1) })
                flyBtn(icon: "arrow.up.to.line", action: { cameraController.move(up: 1) })
            }
            HStack(spacing: 4) {
                flyBtn(icon: "arrow.left", action: { cameraController.move(right: -1) })
                flyBtn(icon: "arrow.down", action: { cameraController.move(forward: -1) })
                flyBtn(icon: "arrow.right", action: { cameraController.move(right: 1) })
            }
            flyBtn(icon: "arrow.down.to.line", action: { cameraController.move(up: -1) })
        }
        .padding(6)
        .background(Color.black.opacity(0.76))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.16), lineWidth: 0.5))
    }

    private func flyBtn(icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 28)
                .background(Color.white.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 7))
        }
    }

    private var statsBadge: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(metadata.formattedDimensions)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
            Text("\(metadata.triangleCount / 1000)k tris · \(metadata.pointCount / 1000)k pts\(textureImage != nil ? " · UV" : "")")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.white.opacity(0.68))
            if renderMode == .qualityHeatmap {
                Text("Red = needs Heal · Green = solid · Purple = healed")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.96, green: 0.72, blue: 0.18))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.black.opacity(0.75))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.14), lineWidth: 0.5))
    }

    private var actionDock: some View {
        HStack(spacing: 6) {
            dockButton(title: "Isolate", icon: "scissors", tint: .white) {
                showIsolateEditor = true
            }
            dockButton(title: "Simplify", icon: "square.3.layers.3d.down.right", tint: .white) {
                showSimplifyEditor = true
            }
            dockButton(title: "Rescan", icon: "bandage", tint: Color(red: 0.96, green: 0.72, blue: 0.18)) {
                showHealRescan = true
            }
            dockButton(title: "AR View", icon: "arkit", tint: .white) {
                launchARQuickLook()
            }
            dockButton(title: "Export", icon: "square.and.arrow.up", tint: .white) {
                showExportSheet = true
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(Color(red: 0.06, green: 0.06, blue: 0.07))
        .overlay(Rectangle().frame(height: 0.5).foregroundStyle(Color.white.opacity(0.12)), alignment: .top)
    }

    private func dockButton(title: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(Color(red: 0.11, green: 0.11, blue: 0.12))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.10), lineWidth: 0.5))
        }
    }

    private func reloadGeometry() {
        if let loaded = try? store.loadMesh(for: metadata.id) {
            mesh = loaded
        }
        pointCloud = store.loadPointCloud(for: metadata.id)
        textureImage = store.loadTextureImage(for: metadata.id)
        nativeUSDZURL = store.nativeUSDZURL(for: metadata.id)
    }

    private func launchARQuickLook() {
        if let native = nativeUSDZURL {
            arPreviewURL = native
            return
        }
        guard !isPreparingAR else { return }
        isPreparingAR = true
        let currentMesh = mesh
        let currentCloud = pointCloud
        let currentTex = textureImage
        let name = metadata.name

        Task {
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("LumaExports", isDirectory: true)
                    return try ModelExporter.export(
                        format: .usdz,
                        mesh: currentMesh,
                        pointCloud: currentCloud,
                        textureImage: currentTex,
                        scanName: name,
                        directory: tempDir
                    )
                }.value
                isPreparingAR = false
                arPreviewURL = url
            } catch {
                isPreparingAR = false
                exportError = "Could not prepare AR view: \(error.localizedDescription)"
            }
        }
    }

    private func exportFile(format: ExportFormat) {
        if format == .usdz, let native = nativeUSDZURL {
            shareURL = native
            return
        }
        do {
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("LumaExports", isDirectory: true)
            let url = try ModelExporter.export(
                format: format,
                mesh: mesh,
                pointCloud: pointCloud,
                textureImage: textureImage,
                scanName: metadata.name,
                directory: tempDir
            )
            shareURL = url
        } catch {
            exportError = "Could not export \(format.rawValue): \(error.localizedDescription)"
        }
    }
}

private struct URLWrapper: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
