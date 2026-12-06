import SwiftUI
import UIKit

struct ScanDetailView: View {
    @EnvironmentObject private var store: ScanStore
    @State var metadata: ScanMetadata

    @State private var mesh = ScanMesh()
    @State private var pointCloud = PointCloudData()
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
            Color(red: 0.043, green: 0.059, blue: 0.090)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                Picker("View Mode", selection: $renderMode) {
                    ForEach(ScanViewRenderMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                ZStack(alignment: .bottomLeading) {
                    SceneKitModelView(
                        mesh: mesh,
                        pointCloud: pointCloud,
                        renderMode: renderMode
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
                pointCloud: pointCloud
            ) { updatedMeta, updatedMesh in
                self.metadata = updatedMeta
                self.mesh = updatedMesh
            }
        }
        .fullScreenCover(isPresented: $showHealRescan) {
            HealRescanView(
                metadata: metadata,
                existingMesh: mesh,
                existingCloud: pointCloud
            ) { updatedMeta, updatedMesh, updatedCloud in
                self.metadata = updatedMeta
                self.mesh = updatedMesh
                self.pointCloud = updatedCloud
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
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
            Text("\(metadata.triangleCount) tris · \(metadata.pointCount) pts")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.75))
            if renderMode == .qualityHeatmap {
                Text("Red = needs Heal · Green = solid · Purple = auto-healed")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.cyan)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var actionDock: some View {
        HStack(spacing: 10) {
            dockButton(title: "Isolate & Heal", icon: "wand.and.stars", tint: .mint) {
                showIsolateEditor = true
            }
            dockButton(title: "Rescan Spot", icon: "bandage.fill", tint: .cyan) {
                showHealRescan = true
            }
            dockButton(title: "View in AR", icon: "arkit", tint: .white) {
                launchARQuickLook()
            }
            dockButton(title: "Export", icon: "square.and.arrow.up", tint: .white) {
                showExportSheet = true
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.white.opacity(0.05))
    }

    private func dockButton(title: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(Color.white.opacity(0.07))
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
    }

    private func reloadGeometry() {
        if let loaded = try? store.loadMesh(for: metadata.id) {
            mesh = loaded
        }
        pointCloud = store.loadPointCloud(for: metadata.id)
    }

    private func launchARQuickLook() {
        do {
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("LumaExports", isDirectory: true)
            let url = try ModelExporter.export(
                format: .usdz,
                mesh: mesh,
                pointCloud: pointCloud,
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
