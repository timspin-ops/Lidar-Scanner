import SwiftUI
import UIKit

struct ScanDetailView: View {
    @EnvironmentObject private var store: ScanStore
    @State var metadata: ScanMetadata

    @State private var mesh = ScanMesh()
    @State private var pointCloud = PointCloudData()
    @State private var textureImage: UIImage?
    @State private var renderMode: ScanViewRenderMode = .textured
    @State private var showIsolateEditor = false
    @State private var showHealRescan = false
    @State private var showExportSheet = false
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

                ZStack(alignment: .bottomLeading) {
                    SceneKitModelView(
                        mesh: mesh,
                        pointCloud: pointCloud,
                        renderMode: renderMode,
                        textureImage: textureImage
                    )

                    statsBadge
                        .padding(14)
                }

                actionDock
            }
        }
        .navigationTitle(metadata.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { reloadGeometry() }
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
            }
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
        .sheet(item: Binding(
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

    private var statsBadge: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(metadata.formattedDimensions)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
            Text("\(metadata.triangleCount / 1000)k tris · \(metadata.pointCount / 1000)k pts\(textureImage != nil ? " · 2K UV" : "")")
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
        HStack(spacing: 8) {
            dockButton(title: "Isolate", icon: "scissors", tint: .white) {
                showIsolateEditor = true
            }
            dockButton(title: "Rescan Spot", icon: "bandage", tint: Color(red: 0.96, green: 0.72, blue: 0.18)) {
                showHealRescan = true
            }
            dockButton(title: "AR View", icon: "arkit", tint: .white) {
                launchARQuickLook()
            }
            dockButton(title: "Export", icon: "square.and.arrow.up", tint: .white) {
                showExportSheet = true
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(red: 0.06, green: 0.06, blue: 0.07))
        .overlay(Rectangle().frame(height: 0.5).foregroundStyle(Color.white.opacity(0.12)), alignment: .top)
    }

    private func dockButton(title: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(Color(red: 0.11, green: 0.11, blue: 0.12))
            .clipShape(RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.white.opacity(0.10), lineWidth: 0.5))
        }
    }

    private func reloadGeometry() {
        if let loaded = try? store.loadMesh(for: metadata.id) {
            mesh = loaded
        }
        pointCloud = store.loadPointCloud(for: metadata.id)
        textureImage = store.loadTextureImage(for: metadata.id)
    }

    private func launchARQuickLook() {
        do {
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("LumaExports", isDirectory: true)
            let url = try ModelExporter.export(
                format: .usdz,
                mesh: mesh,
                pointCloud: pointCloud,
                textureImage: textureImage,
                scanName: metadata.name,
                directory: tempDir
            )
            arPreviewURL = url
        } catch {
            exportError = "Could not prepare AR view: \(error.localizedDescription)"
        }
    }

    private func exportFile(format: ExportFormat) {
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
