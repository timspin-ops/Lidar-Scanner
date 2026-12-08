import SwiftUI
import UIKit

struct ScanLibraryView: View {
    @EnvironmentObject private var store: ScanStore
    @EnvironmentObject private var preferences: ScanPreferences

    let onStartScan: @MainActor (ScanMode) -> Void
    let onOpenScan: (ScanMetadata) -> Void
    let onOpenLiveMeasure: @MainActor () -> Void
    let onOpenWallArt: @MainActor () -> Void

    @State private var isSelecting = false
    @State private var selectedIDs: Set<UUID> = []
    @State private var showDeleteSelectedConfirm = false
    @State private var showDeleteAllConfirm = false
    @State private var renameTarget: ScanMetadata?
    @State private var renameText = ""
    @State private var showNoLiDARAlert = false
    @State private var dashboardExpanded = true

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    telemetryHeader
                    scanDashboardCard
                    specializedToolsMenu

                    galleryHeaderRow

                    if store.scans.isEmpty {
                        emptyGalleryCard
                    } else {
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(store.scans) { scan in
                                ScanCardView(
                                    metadata: scan,
                                    thumbnail: store.loadThumbnail(for: scan.id),
                                    isSelecting: isSelecting,
                                    isSelected: selectedIDs.contains(scan.id)
                                )
                                .onTapGesture {
                                    if isSelecting {
                                        toggleSelection(scan.id)
                                    } else {
                                        onOpenScan(scan)
                                    }
                                }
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

            if isSelecting {
                selectionActionBar
                    .padding(.bottom, 16)
            } else {
                bottomQuickLaunchDock
                    .padding(.bottom, 16)
            }
        }
        .navigationTitle("LumaScan")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if isSelecting {
                    HStack(spacing: 12) {
                        Button(selectedIDs.count == store.scans.count ? "Clear" : "Select All") {
                            if selectedIDs.count == store.scans.count {
                                selectedIDs.removeAll()
                            } else {
                                selectedIDs = Set(store.scans.map(\.id))
                            }
                        }
                        .font(.subheadline.weight(.medium))

                        Button("Done") {
                            isSelecting = false
                            selectedIDs.removeAll()
                        }
                        .font(.subheadline.weight(.bold))
                    }
                } else if !store.scans.isEmpty {
                    Button("Select") {
                        selectedIDs.removeAll()
                        isSelecting = true
                    }
                    .font(.subheadline.weight(.semibold))
                }
            }
        }
        .confirmationDialog(
            "Delete \(selectedIDs.count) Selected Scan\(selectedIDs.count == 1 ? "" : "s")?",
            isPresented: $showDeleteSelectedConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete Selected (\(selectedIDs.count))", role: .destructive) {
                store.deleteScans(selectedIDs)
                selectedIDs.removeAll()
                if store.scans.isEmpty { isSelecting = false }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            "Delete All \(store.scans.count) Scans?",
            isPresented: $showDeleteAllConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete All Models", role: .destructive) {
                store.deleteAllScans()
                selectedIDs.removeAll()
                isSelecting = false
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently removes every saved 3D model, point cloud, and texture from this iPhone.")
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

    // MARK: - Telemetry Header & Home Scan Dashboard

    private var telemetryHeader: some View {
        let totalTris = store.scans.reduce(0) { $0 + $1.triangleCount }
        let lidarOK = LiDARScanManager.isLiDARAvailable

        return HStack(spacing: 12) {
            HStack(spacing: 6) {
                Circle()
                    .fill(lidarOK ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(lidarOK ? "LIDAR ONLINE" : "VIEWER ONLY")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
            }
            Spacer()
            Text("\(store.scans.count) MODELS · \(totalTris / 1000)k TRIS · \(store.formattedStorageUsage)")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.55))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color(red: 0.075, green: 0.075, blue: 0.085))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.white.opacity(0.10), lineWidth: 0.5)
        )
    }

    private var scanDashboardCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    dashboardExpanded.toggle()
                }
            } label: {
                HStack {
                    Label("CAPTURE STUDIO", systemImage: "slider.horizontal.3")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                    Spacer()
                    Text("\(Int((preferences.voxelSize(for: preferences.defaultMode) * 1000).rounded()))mm · \(preferences.texturePreset.rawValue)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Color(red: 0.96, green: 0.72, blue: 0.18))
                    Image(systemName: dashboardExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }

            // Mode selector strip (Object · Room · Night)
            HStack(spacing: 8) {
                ForEach(ScanMode.allCases) { m in
                    let active = preferences.defaultMode == m
                    Button {
                        preferences.defaultMode = m
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Image(systemName: iconForMode(m))
                                    .font(.system(size: 11, weight: .semibold))
                                Text(m.shortLabel)
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                            }
                            Text(subtitleForMode(m))
                                .font(.system(size: 9, design: .monospaced))
                                .opacity(0.75)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .foregroundStyle(active ? .black : .white)
                        .background(active ? Color.white : Color(red: 0.11, green: 0.11, blue: 0.13))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
            }

            if preferences.defaultMode == .object {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("OBJECT ENGINE")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.6))
                        Spacer()
                        Picker("Object Engine", selection: $preferences.objectEngine) {
                            ForEach(ObjectCaptureEngine.allCases) { engine in
                                Text(engine.rawValue).tag(engine)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 215)
                    }
                    Text(preferences.objectEngine == .studioPhotogrammetry
                         ? "Auto-detects object box & removes room background (Apple Studio 3D)"
                         : "Instant center-focused LiDAR for faces, hands & quick scans")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }

            if dashboardExpanded {
                VStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("MESH DETAIL")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.6))
                            Spacer()
                            Text("Up to \(preferences.detailPreset.targetMaxTriangles / 1000)k tris")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.5))
                        }
                        Picker("Mesh Detail", selection: $preferences.detailPreset) {
                            ForEach(DetailPreset.allCases) { preset in
                                Text(preset.rawValue).tag(preset)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("UV PHOTO SKIN")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.6))
                            Picker("UV Skin", selection: $preferences.texturePreset) {
                                ForEach(TextureQualityPreset.allCases) { tp in
                                    Text(tp.rawValue).tag(tp)
                                }
                            }
                            .pickerStyle(.segmented)
                        }

                        VStack(alignment: .leading, spacing: 5) {
                            Text("LIVE OVERLAY")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.6))
                            Picker("Overlay", selection: $preferences.defaultOverlay) {
                                Text("Quality").tag(LiveOverlayMode.qualityMap)
                                Text("Blueprint").tag(LiveOverlayMode.unscannedMask)
                                Text("Mesh").tag(LiveOverlayMode.wireframe)
                            }
                            .pickerStyle(.segmented)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("LIDAR RANGE")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.6))
                            Spacer()
                            Text(String(format: "%.1f m", preferences.maxRangeMeters))
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color(red: 0.96, green: 0.72, blue: 0.18))
                        }
                        Slider(value: $preferences.maxRangeMeters, in: 1.2...5.0, step: 0.2)
                            .tint(.white)
                    }

                    Toggle(isOn: $preferences.hapticsEnabled) {
                        Text("Guidance & Keyframe Haptics")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .tint(Color(red: 0.96, green: 0.72, blue: 0.18))
                }
            }

            Button {
                launch(mode: preferences.defaultMode)
            } label: {
                HStack(spacing: 10) {
                    Circle()
                        .fill(preferences.defaultMode == .night ? Color.green : Color(red: 0.96, green: 0.72, blue: 0.18))
                        .frame(width: 9, height: 9)
                    Text("Launch \(preferences.defaultMode.displayName)")
                        .font(.system(size: 15, weight: .bold))
                }
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 11))
            }
        }
        .padding(14)
        .background(Color(red: 0.075, green: 0.075, blue: 0.085))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.white.opacity(0.11), lineWidth: 0.5)
        )
    }

    private var specializedToolsMenu: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("SPATIAL TOOLS")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .tracking(1.0)
                .foregroundStyle(.white.opacity(0.65))
                .padding(.top, 2)

            wallArtStudioBannerCard
            liveMeasureBannerCard
        }
    }

    private var wallArtStudioBannerCard: some View {
        Button {
            onOpenWallArt()
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11)
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 1.0, green: 0.72, blue: 0.18).opacity(0.32), Color.orange.opacity(0.24)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 46, height: 46)
                    Image(systemName: "photo.artframe")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(Color(red: 1.0, green: 0.78, blue: 0.22))
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("WALL ART STUDIO")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                        Text("ART AR")
                            .font(.system(size: 8, weight: .black, design: .monospaced))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color(red: 1.0, green: 0.78, blue: 0.22))
                            .clipShape(Capsule())
                    }
                    Text("Measure Paintings · Swap Art from Photos · Inches & cm")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color(red: 1.0, green: 0.78, blue: 0.22))
            }
            .padding(12)
            .background(Color(red: 0.09, green: 0.075, blue: 0.045))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color(red: 1.0, green: 0.78, blue: 0.22).opacity(0.38), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
    }

    private var liveMeasureBannerCard: some View {
        Button {
            onOpenLiveMeasure()
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11)
                        .fill(
                            LinearGradient(
                                colors: [Color.mint.opacity(0.28), Color.cyan.opacity(0.26)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 46, height: 46)
                    Image(systemName: "ruler.fill")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(.mint)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("LIVE BLUEPRINT MEASURE")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                        Text("CAD")
                            .font(.system(size: 8, weight: .black, design: .monospaced))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.mint)
                            .clipShape(Capsule())
                    }
                    Text("Doorways · Stairs · Protractor Angles · Night 3D Blueprint")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.mint)
            }
            .padding(12)
            .background(Color(red: 0.045, green: 0.08, blue: 0.095))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.mint.opacity(0.35), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
    }

    private var galleryHeaderRow: some View {
        HStack {
            Text("SAVED MODELS")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .tracking(1.0)
                .foregroundStyle(.white.opacity(0.65))
            Spacer()
            if !store.scans.isEmpty && !isSelecting {
                Button("Delete All") {
                    showDeleteAllConfirm = true
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.red.opacity(0.9))
            }
        }
        .padding(.top, 4)
    }

    private var emptyGalleryCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.white.opacity(0.45))
            Text("No saved models yet")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
            Text("Configure detail & range above, then tap Launch to scan an object, full room, or dark space.")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.5))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .background(Color(red: 0.06, green: 0.06, blue: 0.07))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.08), lineWidth: 0.5))
    }

    // MARK: - Bottom Docks

    private var bottomQuickLaunchDock: some View {
        HStack(spacing: 12) {
            Button {
                launch(mode: preferences.defaultMode)
            } label: {
                HStack(spacing: 9) {
                    Circle()
                        .fill(Color(red: 0.96, green: 0.72, blue: 0.18))
                        .frame(width: 9, height: 9)
                    Text("Scan")
                        .font(.system(size: 15, weight: .bold))
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 24)
                .frame(height: 48)
                .background(Color.white)
                .clipShape(Capsule())
            }

            Button {
                launch(mode: .night)
            } label: {
                Image(systemName: "moon.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(Color(red: 0.10, green: 0.10, blue: 0.11))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.5))
            }
            .accessibilityLabel("Night Vision LiDAR")
        }
        .shadow(color: .black.opacity(0.7), radius: 16, y: 6)
    }

    private var selectionActionBar: some View {
        HStack(spacing: 10) {
            Button(role: .destructive) {
                showDeleteSelectedConfirm = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "trash")
                    Text("Delete (\(selectedIDs.count))")
                        .fontWeight(.semibold)
                }
                .font(.subheadline)
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .frame(height: 46)
                .background(selectedIDs.isEmpty ? Color.red.opacity(0.25) : Color.red)
                .clipShape(Capsule())
            }
            .disabled(selectedIDs.isEmpty)

            Button(role: .destructive) {
                showDeleteAllConfirm = true
            } label: {
                Text("Delete All")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 18)
                    .frame(height: 46)
                    .background(Color(red: 0.11, green: 0.11, blue: 0.12))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.red.opacity(0.45), lineWidth: 0.5))
            }
            .disabled(store.scans.isEmpty)
        }
        .shadow(color: .black.opacity(0.75), radius: 16, y: 6)
    }

    private func toggleSelection(_ id: UUID) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }

    private func iconForMode(_ mode: ScanMode) -> String {
        switch mode {
        case .object: return "cube"
        case .space: return "square.dashed"
        case .night: return "moon.fill"
        }
    }

    private func subtitleForMode(_ mode: ScanMode) -> String {
        switch mode {
        case .object:
            return preferences.objectEngine == .studioPhotogrammetry ? "Studio 3D" : "\(Int((preferences.voxelSize(for: .object) * 1000).rounded()))mm LiDAR"
        case .space:
            return "\(Int((preferences.voxelSize(for: .space) * 1000).rounded()))mm TSDF"
        case .night:
            return "Camera Off"
        }
    }

    @MainActor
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
    let isSelecting: Bool
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topLeading) {
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(height: 170)
                        .clipped()
                } else {
                    Rectangle()
                        .fill(Color(red: 0.08, green: 0.08, blue: 0.09))
                        .frame(height: 170)
                        .overlay {
                            Image(systemName: "cube")
                                .font(.title2)
                                .foregroundStyle(.white.opacity(0.35))
                        }
                }

                HStack {
                    HStack(spacing: 4) {
                        tagPill(metadata.mode.shortLabel)
                        if metadata.hasNativeUSDZ == true {
                            tagPill("3D STUDIO")
                        }
                        if metadata.hasTextureAtlas == true {
                            tagPill("UV")
                        }
                    }
                    Spacer()
                    if isSelecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(isSelected ? Color(red: 0.96, green: 0.72, blue: 0.18) : .white.opacity(0.8))
                            .shadow(color: .black.opacity(0.8), radius: 4)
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
            .padding(.vertical, 9)
        }
        .background(Color(red: 0.075, green: 0.075, blue: 0.085))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(
                    isSelected ? Color(red: 0.96, green: 0.72, blue: 0.18) : Color.white.opacity(0.10),
                    lineWidth: isSelected ? 1.5 : 0.5
                )
        )
    }

    private func tagPill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.black.opacity(0.72))
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.white.opacity(0.15), lineWidth: 0.5))
    }
}
