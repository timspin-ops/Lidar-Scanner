import SwiftUI
import UIKit

struct ScanLibraryView: View {
    @EnvironmentObject private var store: ScanStore
    @EnvironmentObject private var preferences: ScanPreferences

    let onStartScan: @MainActor (ScanMode) -> Void
    let onOpenScan: (ScanMetadata) -> Void
    let onOpenLiveMeasure: @MainActor () -> Void
    let onOpenWallArt: @MainActor () -> Void
    let onOpenGalleryRooms: @MainActor () -> Void
    let onOpenArtCatalog: @MainActor () -> Void

    @State private var isSelecting = false
    @State private var selectedIDs: Set<UUID> = []
    @State private var showDeleteSelectedConfirm = false
    @State private var showDeleteAllConfirm = false
    @State private var renameTarget: ScanMetadata?
    @State private var renameText = ""
    @State private var showNoLiDARAlert = false
    @State private var showMoreToolsSheet = false
    @State private var showSettingsSheet = false

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        ZStack(alignment: .bottom) {
            GalleryTheme.canvas.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    galleryHeader

                    if !LiDARScanManager.isLiDARAvailable {
                        lidarNoticeBanner
                    }

                    wallArtHeroCard
                    artCatalogHeroCard
                    galleryCuratorHeroCard
                    blueprintHeroCard
                    moreToolsRow

                    if !store.scans.isEmpty {
                        savedScansHeader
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

                    Spacer(minLength: isSelecting ? 84 : 28)
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
            }

            if isSelecting {
                selectionActionBar
                    .padding(.bottom, 16)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showMoreToolsSheet) {
            moreToolsSheet
        }
        .sheet(isPresented: $showSettingsSheet) {
            settingsSheet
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
            Text("Live 3D LiDAR capture requires an iPhone Pro with a LiDAR Scanner.")
        }
    }

    // MARK: - Editorial Header

    private var galleryHeader: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Wallwright")
                    .font(GalleryTheme.title(32, weight: .semibold))
                    .foregroundStyle(GalleryTheme.ink)
                Text("True-scale wall art & room measure")
                    .font(GalleryTheme.body(14, weight: .regular))
                    .foregroundStyle(GalleryTheme.inkSecondary)
            }

            Spacer()

            HStack(spacing: 8) {
                if isSelecting {
                    Button(selectedIDs.count == store.scans.count ? "Clear" : "All") {
                        if selectedIDs.count == store.scans.count {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = Set(store.scans.map(\.id))
                        }
                    }
                    .font(GalleryTheme.body(13, weight: .semibold))
                    .foregroundStyle(GalleryTheme.accent)
                    .padding(.horizontal, 10)
                    .frame(height: 36)
                    .background(GalleryTheme.surface)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(GalleryTheme.hairline, lineWidth: 1))

                    Button("Done") {
                        isSelecting = false
                        selectedIDs.removeAll()
                    }
                    .font(GalleryTheme.body(13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(GalleryTheme.ink)
                    .clipShape(Capsule())
                } else {
                    if !store.scans.isEmpty {
                        Button("Select") {
                            selectedIDs.removeAll()
                            isSelecting = true
                        }
                        .font(GalleryTheme.body(13, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(GalleryTheme.surface)
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(GalleryTheme.hairline, lineWidth: 1))
                    }

                    Button {
                        showSettingsSheet = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(GalleryTheme.body(14, weight: .semibold))
                            .foregroundStyle(GalleryTheme.ink)
                            .frame(width: 36, height: 36)
                            .background(GalleryTheme.surface)
                            .clipShape(Circle())
                            .overlay(Circle().stroke(GalleryTheme.hairline, lineWidth: 1))
                    }
                    .accessibilityLabel("Settings and Guide")
                }
            }
        }
        .padding(.top, 4)
    }

    private var lidarNoticeBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle")
                .font(GalleryTheme.body(15, weight: .semibold))
                .foregroundStyle(GalleryTheme.accent)
            Text("Standard ARKit Ready · Wall Art & Blueprint work on all iPhones (3D LiDAR tools require iPhone Pro).")
                .font(GalleryTheme.body(12, weight: .medium))
                .foregroundStyle(GalleryTheme.inkSecondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(GalleryTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(GalleryTheme.hairline, lineWidth: 1))
    }

    // MARK: - Primary Hero 1: Wall Art Studio

    private var wallArtHeroCard: some View {
        Button {
            onOpenWallArt()
        } label: {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("FEATURED STUDIO")
                            .font(GalleryTheme.body(11, weight: .semibold))
                            .tracking(1.1)
                            .foregroundStyle(GalleryTheme.accent)

                        Text("Wall Art Studio")
                            .font(GalleryTheme.title(24, weight: .semibold))
                            .foregroundStyle(GalleryTheme.ink)
                    }

                    Spacer()

                    // Architectural hanging-frame motif
                    HStack(alignment: .center, spacing: 5) {
                        RoundedRectangle(cornerRadius: 2)
                            .stroke(GalleryTheme.hairline, lineWidth: 1.2)
                            .frame(width: 18, height: 24)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(GalleryTheme.accentSoft)
                            .overlay(RoundedRectangle(cornerRadius: 2).stroke(GalleryTheme.accent, lineWidth: 1.4))
                            .frame(width: 26, height: 34)
                        RoundedRectangle(cornerRadius: 2)
                            .stroke(GalleryTheme.hairline, lineWidth: 1.2)
                            .frame(width: 18, height: 24)
                    }
                }

                Text("Measure paintings on your wall, drop pins anywhere, and drag up to 5 photos into place at real scale.")
                    .font(GalleryTheme.body(14, weight: .regular))
                    .foregroundStyle(GalleryTheme.inkSecondary)
                    .multilineTextAlignment(.leading)

                HStack {
                    HStack(spacing: 12) {
                        featurePill(icon: "ruler", text: "Auto Size")
                        featurePill(icon: "hand.draw", text: "Drag & Swap")
                        featurePill(icon: "mappin.and.ellipse", text: "Pin Wall")
                    }

                    Spacer()

                    HStack(spacing: 6) {
                        Text("Open Studio")
                            .font(GalleryTheme.body(14, weight: .semibold))
                        Image(systemName: "arrow.right")
                            .font(GalleryTheme.body(12, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(GalleryTheme.accent)
                    .clipShape(Capsule())
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GalleryTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(
                RoundedRectangle(cornerRadius: 18)
                    .stroke(GalleryTheme.hairline, lineWidth: 1)
            )
            .shadow(color: GalleryTheme.ink.opacity(0.05), radius: 12, y: 4)
        }
        .buttonStyle(.plain)
    }

    private func featurePill(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(GalleryTheme.body(11, weight: .medium))
            Text(text)
                .font(GalleryTheme.body(11, weight: .medium))
        }
        .foregroundStyle(GalleryTheme.inkSecondary)
    }

    // MARK: - Primary Hero 2: Art Catalog & Walk Scan

    private var artCatalogHeroCard: some View {
        Button {
            onOpenArtCatalog()
        } label: {
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 12)
                    .fill(GalleryTheme.accentSoft)
                    .frame(width: 52, height: 52)
                    .overlay {
                        Image(systemName: "photo.stack")
                            .font(GalleryTheme.body(21, weight: .medium))
                            .foregroundStyle(GalleryTheme.accent)
                    }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Art Catalog & Walk Scan")
                        .font(GalleryTheme.title(20, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                    Text("Walk rooms to auto-crop, measure & map works (Wall A/B/C), or export PDF.")
                        .font(GalleryTheme.body(13, weight: .regular))
                        .foregroundStyle(GalleryTheme.inkSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                Spacer(minLength: 4)

                Text("Catalog")
                    .font(GalleryTheme.body(13, weight: .semibold))
                    .foregroundStyle(GalleryTheme.accent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(GalleryTheme.accentSoft)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(GalleryTheme.accent.opacity(0.35), lineWidth: 1))
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GalleryTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(GalleryTheme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Primary Hero 3: Gallery Room Curator (Clean Flat-Plane 3D Rooms)

    private var galleryCuratorHeroCard: some View {
        Button {
            onOpenGalleryRooms()
        } label: {
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 12)
                    .fill(GalleryTheme.sage.opacity(0.12))
                    .frame(width: 52, height: 52)
                    .overlay {
                        Image(systemName: "building.columns")
                            .font(GalleryTheme.body(21, weight: .medium))
                            .foregroundStyle(GalleryTheme.sage)
                    }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Gallery Room Curator")
                        .font(GalleryTheme.title(20, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                    Text("Scan rooms into clean flat planes & curate large works across walls.")
                        .font(GalleryTheme.body(13, weight: .regular))
                        .foregroundStyle(GalleryTheme.inkSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                Spacer(minLength: 4)

                Text("Rooms")
                    .font(GalleryTheme.body(13, weight: .semibold))
                    .foregroundStyle(GalleryTheme.sage)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(GalleryTheme.sage.opacity(0.12))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(GalleryTheme.sage.opacity(0.35), lineWidth: 1))
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GalleryTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(GalleryTheme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Primary Hero 3: Blueprint Measure

    private var blueprintHeroCard: some View {
        Button {
            onOpenLiveMeasure()
        } label: {
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 12)
                    .fill(GalleryTheme.surfaceMuted)
                    .frame(width: 52, height: 52)
                    .overlay {
                        Image(systemName: "viewfinder")
                            .font(GalleryTheme.body(22, weight: .medium))
                            .foregroundStyle(GalleryTheme.ink)
                    }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Blueprint Measure")
                        .font(GalleryTheme.title(20, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                    Text("Doorways, walls, polygon area & curved protractor angles.")
                        .font(GalleryTheme.body(13, weight: .regular))
                        .foregroundStyle(GalleryTheme.inkSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                Spacer(minLength: 4)

                Text("Measure")
                    .font(GalleryTheme.body(13, weight: .semibold))
                    .foregroundStyle(GalleryTheme.ink)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(GalleryTheme.surfaceMuted)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(GalleryTheme.hairline, lineWidth: 1))
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GalleryTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(GalleryTheme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Secondary Compact Row: 3D Capture & Night Tools

    private var moreToolsRow: some View {
        Button {
            showMoreToolsSheet = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "cube.transparent")
                    .font(GalleryTheme.body(16, weight: .medium))
                    .foregroundStyle(GalleryTheme.sage)
                    .frame(width: 36, height: 36)
                    .background(GalleryTheme.sage.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 9))

                VStack(alignment: .leading, spacing: 2) {
                    Text("More Studio Tools")
                        .font(GalleryTheme.body(15, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                    Text("3D Object Capture, Room Scan & Night Vision")
                        .font(GalleryTheme.body(12, weight: .regular))
                        .foregroundStyle(GalleryTheme.inkSecondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(GalleryTheme.body(12, weight: .semibold))
                    .foregroundStyle(GalleryTheme.inkSecondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(GalleryTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(GalleryTheme.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Saved Scans Gallery

    private var savedScansHeader: some View {
        HStack {
            Text("Saved 3D Scans")
                .font(GalleryTheme.title(19, weight: .semibold))
                .foregroundStyle(GalleryTheme.ink)
            Spacer()
            Text("\(store.scans.count) · \(store.formattedStorageUsage)")
                .font(GalleryTheme.metric(12, weight: .medium))
                .foregroundStyle(GalleryTheme.inkSecondary)
        }
        .padding(.top, 4)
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
                .font(GalleryTheme.body(14, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .frame(height: 44)
                .background(selectedIDs.isEmpty ? Color.red.opacity(0.35) : Color.red)
                .clipShape(Capsule())
            }
            .disabled(selectedIDs.isEmpty)

            Button(role: .destructive) {
                showDeleteAllConfirm = true
            } label: {
                Text("Delete All")
                    .font(GalleryTheme.body(14, weight: .semibold))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 18)
                    .frame(height: 44)
                    .background(GalleryTheme.surface)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.red.opacity(0.4), lineWidth: 1))
            }
            .disabled(store.scans.isEmpty)
        }
        .shadow(color: GalleryTheme.ink.opacity(0.14), radius: 12, y: 4)
    }

    // MARK: - More Tools Sheet

    private var moreToolsSheet: some View {
        NavigationStack {
            List {
                Section {
                    toolSheetRow(
                        title: "3D Object Scan",
                        subtitle: preferences.objectEngine == .studioPhotogrammetry
                            ? "Guided turntable capture for sculptures & decor"
                            : "Quick handheld depth scan for small objects",
                        icon: "cube"
                    ) {
                        showMoreToolsSheet = false
                        launch(mode: .object)
                    }

                    toolSheetRow(
                        title: "Room 3D Scan",
                        subtitle: "Full spatial mesh & photo texture of a room",
                        icon: "square.dashed"
                    ) {
                        showMoreToolsSheet = false
                        launch(mode: .space)
                    }

                    toolSheetRow(
                        title: "Night Vision LiDAR",
                        subtitle: "Infrared depth view in dark spaces",
                        icon: "moon.fill"
                    ) {
                        showMoreToolsSheet = false
                        launch(mode: .night)
                    }
                } header: {
                    Text("Secondary Capture Modes")
                        .font(GalleryTheme.body(12, weight: .semibold))
                }
            }
            .scrollContentBackground(.hidden)
            .background(GalleryTheme.canvas)
            .navigationTitle("Studio Tools")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { showMoreToolsSheet = false }
                        .font(GalleryTheme.body(14, weight: .semibold))
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func toolSheetRow(title: String, subtitle: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(GalleryTheme.body(17, weight: .semibold))
                    .foregroundStyle(GalleryTheme.accent)
                    .frame(width: 34, height: 34)
                    .background(GalleryTheme.accentSoft)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(GalleryTheme.body(15, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                    Text(subtitle)
                        .font(GalleryTheme.body(12, weight: .regular))
                        .foregroundStyle(GalleryTheme.inkSecondary)
                }

                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(GalleryTheme.body(12, weight: .semibold))
                    .foregroundStyle(GalleryTheme.inkSecondary)
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Settings & App Guide Sheet

    private var settingsSheet: some View {
        NavigationStack {
            List {
                Section("Quick Wall Art Tips") {
                    tipRow(number: "1", text: "Stand straight facing a well-lit wall 3 to 8 ft away.")
                    tipRow(number: "2", text: "Load up to 5 photos in the bottom tray, then drag any photo onto existing art or a blank wall.")
                    tipRow(number: "3", text: "Set Art Count in Customize if too many small objects appear.")
                }

                Section("3D Scan Preferences") {
                    Picker("Object Engine", selection: $preferences.objectEngine) {
                        ForEach(ObjectCaptureEngine.allCases) { engine in
                            Text(engine.rawValue).tag(engine)
                        }
                    }

                    Picker("Mesh Detail", selection: $preferences.detailPreset) {
                        ForEach(DetailPreset.allCases) { preset in
                            Text(preset.rawValue).tag(preset)
                        }
                    }

                    Picker("Texture Quality", selection: $preferences.texturePreset) {
                        ForEach(TextureQualityPreset.allCases) { tp in
                            Text(tp.rawValue).tag(tp)
                        }
                    }
                }

                Section("About & Privacy") {
                    HStack {
                        Text("LiDAR Sensor")
                        Spacer()
                        Text(LiDARScanManager.isLiDARAvailable ? "Ready" : "Unavailable")
                            .foregroundStyle(LiDARScanManager.isLiDARAvailable ? GalleryTheme.sage : GalleryTheme.inkSecondary)
                    }
                    HStack {
                        Text("Saved Models")
                        Spacer()
                        Text("\(store.scans.count) (\(store.formattedStorageUsage))")
                            .font(GalleryTheme.metric(14, weight: .regular))
                            .foregroundStyle(GalleryTheme.inkSecondary)
                    }
                    Text("All camera frames, measurements, and selected photos stay 100% on your iPhone. Nothing is uploaded to external servers.")
                        .font(GalleryTheme.body(12, weight: .regular))
                        .foregroundStyle(GalleryTheme.inkSecondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(GalleryTheme.canvas)
            .navigationTitle("Settings & Guide")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { showSettingsSheet = false }
                        .font(GalleryTheme.body(14, weight: .semibold))
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func tipRow(number: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number)
                .font(GalleryTheme.metric(12, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(GalleryTheme.accent)
                .clipShape(Circle())
            Text(text)
                .font(GalleryTheme.body(13, weight: .regular))
                .foregroundStyle(GalleryTheme.ink)
        }
        .padding(.vertical, 2)
    }

    // MARK: - Helpers

    private func toggleSelection(_ id: UUID) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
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
                        .frame(height: 150)
                        .clipped()
                } else {
                    Rectangle()
                        .fill(GalleryTheme.surfaceMuted)
                        .frame(height: 150)
                        .overlay {
                            Image(systemName: "cube")
                                .font(.title2)
                                .foregroundStyle(GalleryTheme.inkSecondary.opacity(0.45))
                        }
                }

                HStack {
                    Text(metadata.mode.shortLabel)
                        .font(GalleryTheme.body(10, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(GalleryTheme.hudFill)
                        .clipShape(Capsule())

                    Spacer()
                    if isSelecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(GalleryTheme.body(20, weight: .semibold))
                            .foregroundStyle(isSelected ? GalleryTheme.accent : .white)
                            .shadow(color: .black.opacity(0.45), radius: 3)
                    }
                }
                .padding(8)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(metadata.name)
                    .font(GalleryTheme.body(14, weight: .semibold))
                    .foregroundStyle(GalleryTheme.ink)
                    .lineLimit(1)

                Text(metadata.formattedDimensions)
                    .font(GalleryTheme.metric(12, weight: .regular))
                    .foregroundStyle(GalleryTheme.inkSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
        }
        .background(GalleryTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(
                    isSelected ? GalleryTheme.accent : GalleryTheme.hairline,
                    lineWidth: isSelected ? 1.8 : 1
                )
        )
    }
}
