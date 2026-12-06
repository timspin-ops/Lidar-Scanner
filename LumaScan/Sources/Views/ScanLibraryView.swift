import SwiftUI

struct ScanLibraryView: View {
    @EnvironmentObject private var store: ScanStore
    let onStartScan: (ScanMode) -> Void
    let onOpenScan: (ScanMetadata) -> Void

    @State private var showModePicker = false
    @State private var renameTarget: ScanMetadata?
    @State private var renameText = ""
    @State private var showNoLiDARAlert = false

    private let columns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14)
    ]

    var body: some View {
        ZStack(alignment: .bottom) {
            Color(red: 0.043, green: 0.059, blue: 0.090)
                .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    headerCard

                    if store.scans.isEmpty {
                        emptyStateView
                    } else {
                        LazyVGrid(columns: columns, spacing: 14) {
                            ForEach(store.scans) { scan in
                                ScanCardView(
                                    metadata: scan,
                                    thumbnail: store.loadThumbnail(for: scan.id)
                                )
                                .onTapGesture { onOpenScan(scan) }
                                .contextMenu {
                                    Button {
                                        renameTarget = scan
                                        renameText = scan.name
                                    } label: {
                                        Label("Rename", systemImage: "pencil")
                                    }
                                    Button(role: .destructive) {
                                        store.deleteScan(scan.id)
                                    } label: {
                                        Label("Delete Scan", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }

                    Spacer(minLength: 96)
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
            }

            newScanButton
                .padding(.bottom, 22)
        }
        .navigationTitle("LumaScan")
        .navigationBarTitleDisplayMode(.large)
        .confirmationDialog("Choose Scan Mode", isPresented: $showModePicker, titleVisibility: .visible) {
            ForEach(ScanMode.allCases) { mode in
                Button("\(mode.displayName) — \(mode.subtitle)") {
                    launchIfSupported(mode)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename Scan", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("Scan name", text: $renameText)
            Button("Save") {
                if let target = renameTarget {
                    try? store.renameScan(target.id, to: renameText)
                }
                renameTarget = nil
            }
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }
        .alert("LiDAR Scanner Required", isPresented: $showNoLiDARAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Live 3D LiDAR scanning requires an iPhone Pro or iPad Pro with a LiDAR Scanner. You can still view and inspect saved scans on this device.")
        }
    }

    private var headerCard: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(
                        LinearGradient(
                            colors: [Color.cyan.opacity(0.32), Color.mint.opacity(0.22)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 50, height: 50)
                Image(systemName: "cube.transparent")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.cyan)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Free Unlimited LiDAR Studio")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text("Point cloud, 3D mesh, object isolation & cut-healing — 100% on-device.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.68))
            }
            Spacer()
        }
        .padding(14)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Image(systemName: "viewfinder")
                .font(.system(size: 48, weight: .light))
                .foregroundStyle(.cyan.opacity(0.85))
                .padding(.top, 36)

            Text("No 3D Scans Yet")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)

            Text("Tap New Scan below to capture an object or a room. Guided overlays show exactly which angles still need detail.")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.65))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            HStack(spacing: 12) {
                quickModeButton(mode: .object, icon: "cube.fill")
                quickModeButton(mode: .space, icon: "house.fill")
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .background(Color.white.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 22))
    }

    private func quickModeButton(mode: ScanMode, icon: String) -> some View {
        Button {
            launchIfSupported(mode)
        } label: {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(.cyan)
                Text(mode.displayName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(Color.white.opacity(0.07))
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
    }

    private var newScanButton: some View {
        Button {
            showModePicker = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "camera.metering.center.weighted")
                    .font(.system(size: 18, weight: .bold))
                Text("New LiDAR Scan")
                    .font(.headline)
            }
            .foregroundStyle(Color(red: 0.03, green: 0.06, blue: 0.10))
            .padding(.horizontal, 28)
            .padding(.vertical, 16)
            .background(
                LinearGradient(
                    colors: [Color(red: 0.15, green: 0.87, blue: 0.96), Color(red: 0.25, green: 0.94, blue: 0.75)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .clipShape(Capsule())
            .shadow(color: Color.cyan.opacity(0.40), radius: 16, y: 6)
        }
    }

    private func launchIfSupported(_ mode: ScanMode) {
        if LiDARScanManager.isLiDARAvailable {
            onStartScan(mode)
        } else {
            showNoLiDARAlert = true
        }
    }
}

private struct ScanCardView: View {
    let metadata: ScanMetadata
    let thumbnail: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topTrailing) {
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(height: 146)
                        .clipped()
                } else {
                    Rectangle()
                        .fill(Color.white.opacity(0.06))
                        .frame(height: 146)
                        .overlay {
                            Image(systemName: "cube.transparent")
                                .font(.largeTitle)
                                .foregroundStyle(.cyan.opacity(0.6))
                        }
                }

                HStack(spacing: 4) {
                    if metadata.isIsolated {
                        badgePill(text: "Isolated", color: .mint)
                    }
                    if metadata.healPassCount > 0 {
                        badgePill(text: "Healed ×\(metadata.healPassCount)", color: .cyan)
                    }
                }
                .padding(8)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))

            VStack(alignment: .leading, spacing: 3) {
                Text(metadata.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text("\(metadata.triangleCount / 1000)k tris · \(metadata.pointCount / 1000)k pts")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.62))

                Text(metadata.createdAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.45))
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 6)
        }
        .padding(8)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private func badgePill(text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.black)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color)
            .clipShape(Capsule())
    }
}
