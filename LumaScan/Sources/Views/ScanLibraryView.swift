import SwiftUI

struct ScanLibraryView: View {
    @EnvironmentObject private var store: ScanStore
    @AppStorage("luma.lastScanMode") private var lastScanModeRaw: String = ScanMode.object.rawValue

    let onStartScan: (ScanMode) -> Void
    let onOpenScan: (ScanMetadata) -> Void

    @State private var renameTarget: ScanMetadata?
    @State private var renameText = ""
    @State private var showNoLiDARAlert = false

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    private var preferredMode: ScanMode {
        ScanMode(rawValue: lastScanModeRaw) ?? .object
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if store.scans.isEmpty {
                        emptyStateView
                    } else {
                        LazyVGrid(columns: columns, spacing: 12) {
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

                    Spacer(minLength: 108)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }

            bottomCaptureDock
                .padding(.bottom, 18)
        }
        .navigationTitle("LumaScan")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Text("\(store.scans.count) \(store.scans.count == 1 ? "SCAN" : "SCANS")")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.5))
            }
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
            Text("Live 3D LiDAR capture requires an iPhone Pro or iPad Pro with a LiDAR Scanner.")
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 14) {
            Image(systemName: "viewfinder")
                .font(.system(size: 38, weight: .ultraLight))
                .foregroundStyle(.white.opacity(0.6))
                .padding(.top, 64)

            Text("No Scans Yet")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)

            Text("Tap Scan below to open the live LiDAR viewfinder.\nSwitch between Object, Room, or Camera-Off Night Vision right inside the scanner.")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.5))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }

    private var bottomCaptureDock: some View {
        HStack(spacing: 14) {
            // Direct 1-tap launch into live viewfinder (zero confirmation dialogs!)
            Button {
                launch(mode: preferredMode)
            } label: {
                HStack(spacing: 10) {
                    Circle()
                        .fill(Color(red: 0.96, green: 0.72, blue: 0.18))
                        .frame(width: 10, height: 10)
                    Text("Scan")
                        .font(.system(size: 16, weight: .semibold))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 26)
                .frame(height: 52)
                .background(Color.white)
                .clipShape(Capsule())
            }

            // Quick 1-tap Night Vision shortcut
            Button {
                launch(mode: .night)
            } label: {
                Image(systemName: "moon.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(Color(red: 0.09, green: 0.09, blue: 0.10))
                    .clipShape(Circle())
                    .overlay(
                        Circle()
                            .stroke(Color.white.opacity(0.18), lineWidth: 0.5)
                    )
            }
            .accessibilityLabel("Night Vision LiDAR")
        }
        .shadow(color: .black.opacity(0.65), radius: 18, y: 8)
    }

    private func launch(mode: ScanMode) {
        if LiDARScanManager.isLiDARAvailable || mode == .night {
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
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topLeading) {
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(height: 175)
                        .clipped()
                } else {
                    Rectangle()
                        .fill(Color(red: 0.08, green: 0.08, blue: 0.09))
                        .frame(height: 175)
                        .overlay {
                            Image(systemName: "cube")
                                .font(.title2)
                                .foregroundStyle(.white.opacity(0.35))
                        }
                }

                HStack(spacing: 5) {
                    tagPill(metadata.mode.shortLabel)
                    if metadata.isIsolated {
                        tagPill("CLEANED")
                    }
                    if metadata.healPassCount > 0 {
                        tagPill("+\(metadata.healPassCount)")
                    }
                }
                .padding(8)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(metadata.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text("\(metadata.triangleCount / 1000)k tris · \(metadata.formattedDimensions)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
        }
        .background(Color(red: 0.075, green: 0.075, blue: 0.085))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.white.opacity(0.10), lineWidth: 0.5)
        )
    }

    private func tagPill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.black.opacity(0.70))
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(Color.white.opacity(0.15), lineWidth: 0.5)
            )
    }
}
