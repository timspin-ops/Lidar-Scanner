import ARKit
import PhotosUI
import SceneKit
import SwiftUI
import UIKit
import simd

// MARK: - Gallery Spaces Hub (Multi-Room Curator Library)

struct GallerySpacesHubView: View {
    let onClose: () -> Void

    private let store = GalleryRoomStore()
    @State private var spaces: [GallerySpace] = []
    @State private var editingSpace: GallerySpace?
    @State private var showRoomScanner = false
    @State private var showCustomRoomSheet = false
    @State private var spacePendingDelete: GallerySpace?

    @State private var customName = "Main Gallery"
    @State private var customWidthFeet: Double = 14.0
    @State private var customLengthFeet: Double = 12.0
    @State private var customCeilingFeet: Double = 9.0

    var body: some View {
        NavigationStack {
            ZStack {
                GalleryTheme.canvas.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        headerRow

                        actionCardsRow

                        if spaces.isEmpty {
                            emptyStateCard
                        } else {
                            Text("Saved Gallery Spaces")
                                .font(GalleryTheme.title(19, weight: .semibold))
                                .foregroundStyle(GalleryTheme.ink)
                                .padding(.top, 4)

                            ForEach(spaces) { space in
                                spaceCard(space)
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 12)
                    .padding(.bottom, 28)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                spaces = store.loadSpaces()
            }
            .fullScreenCover(isPresented: $showRoomScanner) {
                GalleryRoomScannerView(
                    onBuilt: { newSpace in
                        spaces.insert(newSpace, at: 0)
                        store.saveSpaces(spaces)
                        showRoomScanner = false
                        editingSpace = newSpace
                    },
                    onCancel: {
                        showRoomScanner = false
                    }
                )
            }
            .fullScreenCover(item: $editingSpace) { space in
                GallerySpaceEditorView(
                    initialSpace: space,
                    store: store,
                    onSave: { updated in
                        if let idx = spaces.firstIndex(where: { $0.id == updated.id }) {
                            spaces[idx] = updated
                        } else {
                            spaces.insert(updated, at: 0)
                        }
                        store.saveSpaces(spaces)
                    },
                    onClose: {
                        spaces = store.loadSpaces()
                        editingSpace = nil
                    }
                )
            }
            .sheet(isPresented: $showCustomRoomSheet) {
                customRoomSheet
            }
            .alert("Delete Room \"\(spacePendingDelete?.name ?? "")\"?", isPresented: Binding(
                get: { spacePendingDelete != nil },
                set: { if !$0 { spacePendingDelete = nil } }
            )) {
                Button("Delete Room", role: .destructive) {
                    if let target = spacePendingDelete {
                        store.deleteSpace(target.id)
                        spaces.removeAll { $0.id == target.id }
                    }
                    spacePendingDelete = nil
                }
                Button("Cancel", role: .cancel) { spacePendingDelete = nil }
            } message: {
                Text("This permanently deletes the room geometry and its hung artwork layouts.")
            }
        }
        .preferredColorScheme(.light)
    }

    private var headerRow: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Gallery Curator")
                    .font(GalleryTheme.title(28, weight: .semibold))
                    .foregroundStyle(GalleryTheme.ink)
                Text("Clean flat-plane 3D rooms for multi-wall curation")
                    .font(GalleryTheme.body(14, weight: .regular))
                    .foregroundStyle(GalleryTheme.inkSecondary)
            }
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(GalleryTheme.body(14, weight: .semibold))
                    .foregroundStyle(GalleryTheme.ink)
                    .frame(width: 36, height: 36)
                    .background(GalleryTheme.surface)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(GalleryTheme.hairline, lineWidth: 1))
            }
        }
    }

    private var actionCardsRow: some View {
        HStack(spacing: 12) {
            Button {
                showRoomScanner = true
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "camera.metering.matrix")
                        .font(GalleryTheme.body(20, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(GalleryTheme.accent)
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                    Text("Scan Room")
                        .font(GalleryTheme.title(18, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                    Text("Rebuild walls into clean flat planes")
                        .font(GalleryTheme.body(12, weight: .regular))
                        .foregroundStyle(GalleryTheme.inkSecondary)
                        .multilineTextAlignment(.leading)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(GalleryTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(GalleryTheme.hairline, lineWidth: 1))
            }
            .buttonStyle(.plain)

            Button {
                customName = "Gallery \(spaces.count + 1)"
                showCustomRoomSheet = true
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "square.split.2x2")
                        .font(GalleryTheme.body(20, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                        .frame(width: 40, height: 40)
                        .background(GalleryTheme.surfaceMuted)
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                    Text("Custom Room")
                        .font(GalleryTheme.title(18, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                    Text("Enter width, length & ceiling height")
                        .font(GalleryTheme.body(12, weight: .regular))
                        .foregroundStyle(GalleryTheme.inkSecondary)
                        .multilineTextAlignment(.leading)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(GalleryTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(GalleryTheme.hairline, lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
    }

    private var emptyStateCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No gallery spaces yet")
                .font(GalleryTheme.body(16, weight: .semibold))
                .foregroundStyle(GalleryTheme.ink)
            Text("Scan a real room or enter room dimensions to curate large pieces across multiple flat walls without raw mesh clutter.")
                .font(GalleryTheme.body(13, weight: .regular))
                .foregroundStyle(GalleryTheme.inkSecondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(GalleryTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(GalleryTheme.hairline, lineWidth: 1))
    }

    private func spaceCard(_ space: GallerySpace) -> some View {
        let wFt = space.boundingWidthMeters * 3.28084
        let lFt = space.boundingLengthMeters * 3.28084
        return HStack(spacing: 10) {
            Button {
                editingSpace = space
            } label: {
                HStack(spacing: 14) {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(GalleryTheme.surfaceMuted)
                        .frame(width: 48, height: 48)
                        .overlay {
                            Text("\(space.walls.count)W")
                                .font(GalleryTheme.metric(14, weight: .bold))
                                .foregroundStyle(GalleryTheme.ink)
                        }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(space.name)
                            .font(GalleryTheme.title(18, weight: .semibold))
                            .foregroundStyle(GalleryTheme.ink)
                        Text(String(format: "%.1f' × %.1f' · %d artworks", wFt, lFt, space.artworks.count))
                            .font(GalleryTheme.metric(12, weight: .medium))
                            .foregroundStyle(GalleryTheme.inkSecondary)
                    }

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(GalleryTheme.body(13, weight: .semibold))
                        .foregroundStyle(GalleryTheme.inkSecondary)
                }
            }
            .buttonStyle(.plain)

            Button {
                spacePendingDelete = space
            } label: {
                Image(systemName: "trash")
                    .font(GalleryTheme.body(14, weight: .semibold))
                    .foregroundStyle(.red)
                    .frame(width: 36, height: 36)
                    .background(Color.red.opacity(0.08))
                    .clipShape(Circle())
            }
            .accessibilityLabel("Delete \(space.name)")
        }
        .padding(14)
        .background(GalleryTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(GalleryTheme.hairline, lineWidth: 1))
        .contextMenu {
            Button(role: .destructive) {
                spacePendingDelete = space
            } label: {
                Label("Delete Room", systemImage: "trash")
            }
        }
    }

    private var customRoomSheet: some View {
        NavigationStack {
            Form {
                Section("Room Name") {
                    TextField("Room name", text: $customName)
                }

                Section("Dimensions (Feet)") {
                    Stepper(value: $customWidthFeet, in: 6...60, step: 0.5) {
                        HStack {
                            Text("Width")
                            Spacer()
                            Text(String(format: "%.1f ft", customWidthFeet))
                                .font(GalleryTheme.metric(14, weight: .semibold))
                        }
                    }
                    Stepper(value: $customLengthFeet, in: 6...60, step: 0.5) {
                        HStack {
                            Text("Length")
                            Spacer()
                            Text(String(format: "%.1f ft", customLengthFeet))
                                .font(GalleryTheme.metric(14, weight: .semibold))
                        }
                    }
                    Stepper(value: $customCeilingFeet, in: 7...18, step: 0.5) {
                        HStack {
                            Text("Ceiling")
                            Spacer()
                            Text(String(format: "%.1f ft", customCeilingFeet))
                                .font(GalleryTheme.metric(14, weight: .semibold))
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(GalleryTheme.canvas)
            .navigationTitle("Custom Gallery Room")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { showCustomRoomSheet = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Create") {
                        let mPerFt: Float = 0.3048
                        let room = GalleryRoomBuilder.buildCustomRectangularRoom(
                            name: customName,
                            widthMeters: Float(customWidthFeet) * mPerFt,
                            lengthMeters: Float(customLengthFeet) * mPerFt,
                            ceilingHeightMeters: Float(customCeilingFeet) * mPerFt
                        )
                        spaces.insert(room, at: 0)
                        store.saveSpaces(spaces)
                        showCustomRoomSheet = false
                        editingSpace = room
                    }
                    .font(GalleryTheme.body(15, weight: .semibold))
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Live AR Room Plane Scanner

private struct GalleryRoomScannerView: View {
    @StateObject private var manager = GalleryRoomScanManager()
    let onBuilt: (GallerySpace) -> Void
    let onCancel: () -> Void

    @State private var roomName = "Scanned Gallery"

    var body: some View {
        ZStack {
            GalleryScannerARRepresentable(manager: manager)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                HStack {
                    Button(action: onCancel) {
                        Image(systemName: "xmark")
                            .font(GalleryTheme.body(14, weight: .semibold))
                            .foregroundStyle(GalleryTheme.ink)
                            .frame(width: 38, height: 38)
                            .background(GalleryTheme.hudFill)
                            .clipShape(Circle())
                            .overlay(Circle().stroke(GalleryTheme.hudBorder, lineWidth: 0.9))
                    }
                    Spacer()
                    Text(manager.statusMessage)
                        .font(GalleryTheme.body(12, weight: .medium))
                        .foregroundStyle(GalleryTheme.ink)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(GalleryTheme.hudFill)
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(GalleryTheme.hudBorder, lineWidth: 0.9))
                    Spacer()
                }

                Spacer()

                VStack(spacing: 12) {
                    HStack(spacing: 12) {
                        statBox(label: "Flat Walls", value: "\(manager.detectedWallCount)")
                        statBox(
                            label: "Footprint",
                            value: manager.estimatedWidthMeters > 0
                                ? String(format: "%.1f' × %.1f'", manager.estimatedWidthMeters * 3.28084, manager.estimatedLengthMeters * 3.28084)
                                : "Scanning"
                        )
                        statBox(
                            label: "Ceiling",
                            value: String(format: "%.1f'", manager.estimatedCeilingMeters * 3.28084)
                        )
                    }

                    TextField("Room Name", text: $roomName)
                        .font(GalleryTheme.body(15, weight: .medium))
                        .padding(.horizontal, 12)
                        .frame(height: 40)
                        .background(GalleryTheme.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(GalleryTheme.hairline, lineWidth: 1))

                    Button {
                        let space = manager.buildScannedGallerySpace(name: roomName)
                        onBuilt(space)
                    } label: {
                        Text("Build Clean Flat-Wall Room")
                            .font(GalleryTheme.body(15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(GalleryTheme.accent)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
                .padding(14)
                .background(GalleryTheme.hudFill)
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(GalleryTheme.hudBorder, lineWidth: 0.9))
            }
            .padding(14)
        }
        .onAppear { manager.start() }
        .onDisappear { manager.stop() }
    }

    private func statBox(label: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(label)
                .font(GalleryTheme.body(11, weight: .medium))
                .foregroundStyle(GalleryTheme.inkSecondary)
            Text(value)
                .font(GalleryTheme.metric(15, weight: .bold))
                .foregroundStyle(GalleryTheme.ink)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(GalleryTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

private struct GalleryScannerARRepresentable: UIViewRepresentable {
    let manager: GalleryRoomScanManager

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.session = manager.arSession
        view.automaticallyUpdatesLighting = true
        return view
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {}
}

// MARK: - Interactive 3D Clean-Plane Gallery Curator

private enum CuratorViewMode: String, CaseIterable, Identifiable {
    case focusWall = "Focus Wall"
    case dollhouse = "3D Dollhouse"
    var id: String { rawValue }
}

private enum CuratorSizePreset: String, CaseIterable, Identifiable {
    case s16x20 = "16×20\""
    case s24x36 = "24×36\""
    case s36x48 = "36×48\""
    case s48x60 = "48×60\""
    var id: String { rawValue }

    var meters: SIMD2<Float> {
        let m: Float = 0.0254
        switch self {
        case .s16x20: return SIMD2<Float>(16 * m, 20 * m)
        case .s24x36: return SIMD2<Float>(24 * m, 36 * m)
        case .s36x48: return SIMD2<Float>(36 * m, 48 * m)
        case .s48x60: return SIMD2<Float>(48 * m, 60 * m)
        }
    }
}

struct GallerySpaceEditorView: View {
    let store: GalleryRoomStore
    let onSave: (GallerySpace) -> Void
    let onClose: () -> Void

    @State private var space: GallerySpace
    @State private var selectedWallID: UUID?
    @State private var selectedArtID: UUID?
    @State private var viewMode: CuratorViewMode = .focusWall
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var artImages: [UUID: UIImage] = [:]
    @State private var savedGroups: [ArtPhotoGroup] = []
    @State private var resetCameraTrigger: Int = 0
    @State private var reportPDFURL: CuratorShareURL?

    init(
        initialSpace: GallerySpace,
        store: GalleryRoomStore,
        onSave: @escaping (GallerySpace) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.store = store
        self.onSave = onSave
        self.onClose = onClose
        _space = State(initialValue: initialSpace)
        _selectedWallID = State(initialValue: initialSpace.walls.first?.id)
    }

    private var selectedWall: GalleryWall? {
        space.walls.first { $0.id == selectedWallID } ?? space.walls.first
    }

    private var selectedArtIndex: Int? {
        guard let id = selectedArtID else { return nil }
        return space.artworks.firstIndex { $0.id == id }
    }

    var body: some View {
        ZStack {
            GalleryTheme.canvas.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)

                // Clean-Plane 3D SceneKit Room
                ZStack(alignment: .bottom) {
                    GalleryRoomSceneRepresentable(
                        space: space,
                        selectedWallID: selectedWall?.id,
                        selectedArtID: selectedArtID,
                        viewMode: viewMode,
                        artImages: artImages,
                        resetCameraTrigger: resetCameraTrigger,
                        onSelectArt: { artID in
                            selectedArtID = artID
                            if let art = space.artworks.first(where: { $0.id == artID }) {
                                selectedWallID = art.wallID
                            }
                        },
                        onSelectWall: { wallID in
                            selectedWallID = wallID
                            selectedArtID = space.artworks.first(where: { $0.wallID == wallID })?.id
                        }
                    )

                    VStack(spacing: 0) {
                        HStack {
                            Text("1-finger angle · 2-finger move model · Pinch zoom")
                                .font(GalleryTheme.body(11, weight: .medium))
                                .foregroundStyle(GalleryTheme.ink)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(GalleryTheme.hudFill)
                                .clipShape(Capsule())
                                .overlay(Capsule().stroke(GalleryTheme.hudBorder, lineWidth: 0.8))

                            Spacer()

                            Button {
                                resetCameraTrigger += 1
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.counterclockwise")
                                    Text("Reset")
                                }
                                .font(GalleryTheme.body(11, weight: .semibold))
                                .foregroundStyle(GalleryTheme.ink)
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .background(GalleryTheme.hudFill)
                                .clipShape(Capsule())
                                .overlay(Capsule().stroke(GalleryTheme.hudBorder, lineWidth: 0.8))
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 10)

                        Spacer()
                    }

                    wallSelectorStrip
                        .padding(10)
                }

                // Bottom Curation Console
                curatorConsole
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(GalleryTheme.surface)
                    .overlay(alignment: .top) {
                        Rectangle().fill(GalleryTheme.hairline).frame(height: 1)
                    }
            }
        }
        .onAppear {
            loadInitialAssets()
        }
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            Task { @MainActor in
                var loaded: [UIImage] = []
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let img = UIImage(data: data) {
                        loaded.append(img)
                    }
                }
                if !loaded.isEmpty {
                    addArtworksToSelectedWall(loaded)
                }
                pickerItems = []
            }
        }
        .sheet(item: $reportPDFURL) { item in
            CuratorShareSheet(items: [item.url])
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button(action: onClose) {
                Image(systemName: "chevron.left")
                    .font(GalleryTheme.body(14, weight: .semibold))
                    .foregroundStyle(GalleryTheme.ink)
                    .frame(width: 36, height: 36)
                    .background(GalleryTheme.surface)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(GalleryTheme.hairline, lineWidth: 1))
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(space.name)
                    .font(GalleryTheme.title(18, weight: .semibold))
                    .foregroundStyle(GalleryTheme.ink)
                    .lineLimit(1)
                if let wall = selectedWall {
                    Text("\(wall.label) · \(String(format: "%.1f ft", wall.lengthMeters * 3.28084)) wide")
                        .font(GalleryTheme.metric(11, weight: .medium))
                        .foregroundStyle(GalleryTheme.inkSecondary)
                }
            }

            Spacer()

            Picker("View", selection: $viewMode) {
                ForEach(CuratorViewMode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 160)

            Menu {
                Button {
                    let pdf = buildRoomReportPDF()
                    WallArtHangingReportGenerator.presentPrintDialog(
                        pdfData: pdf,
                        jobName: "\(space.name) Hanging Report"
                    )
                } label: {
                    Label("Print Room & Nail Report", systemImage: "printer.fill")
                }

                Button {
                    let pdf = buildRoomReportPDF()
                    if let url = WallArtHangingReportGenerator.writeTemporaryPDF(pdf, fileName: "\(space.name)-Hanging-Report") {
                        reportPDFURL = CuratorShareURL(url: url)
                    }
                } label: {
                    Label("Share / Save PDF Report", systemImage: "doc.richtext")
                }
            } label: {
                Image(systemName: "printer")
                    .font(GalleryTheme.body(14, weight: .semibold))
                    .foregroundStyle(GalleryTheme.ink)
                    .frame(width: 34, height: 34)
                    .background(GalleryTheme.surface)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(GalleryTheme.hairline, lineWidth: 1))
            }
        }
    }

    private var wallSelectorStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(space.walls) { wall in
                    let isSel = (wall.id == selectedWall?.id)
                    let wallArtCount = space.artworks.filter { $0.wallID == wall.id }.count
                    Button {
                        selectedWallID = wall.id
                        selectedArtID = space.artworks.first(where: { $0.wallID == wall.id })?.id
                    } label: {
                        HStack(spacing: 5) {
                            Text(wall.label)
                                .font(GalleryTheme.body(12, weight: .semibold))
                            if wallArtCount > 0 {
                                Text("\(wallArtCount)")
                                    .font(GalleryTheme.metric(11, weight: .bold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(isSel ? Color.white.opacity(0.22) : GalleryTheme.surfaceMuted)
                                    .clipShape(Capsule())
                            }
                        }
                        .foregroundStyle(isSel ? .white : GalleryTheme.ink)
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .background(isSel ? GalleryTheme.ink : GalleryTheme.hudFill)
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(isSel ? GalleryTheme.ink : GalleryTheme.hudBorder, lineWidth: 0.9))
                    }
                }
            }
        }
    }

    private var curatorConsole: some View {
        VStack(spacing: 10) {
            if let idx = selectedArtIndex {
                let art = space.artworks[idx]
                let maxPos = max(0.3, (selectedWall?.lengthMeters ?? 3.0) - art.widthMeters * 0.5)
                let minPos = min(maxPos, art.widthMeters * 0.5)

                VStack(spacing: 8) {
                    HStack {
                        Text(String(format: "%.0f\" × %.0f\" · Center %.0f\" up", art.widthMeters * 39.3701, art.heightMeters * 39.3701, art.centerHeightMeters * 39.3701))
                            .font(GalleryTheme.metric(13, weight: .bold))
                            .foregroundStyle(GalleryTheme.ink)
                        Spacer()
                        Button(role: .destructive) {
                            removeSelectedArtwork()
                        } label: {
                            Image(systemName: "trash")
                                .font(GalleryTheme.body(14, weight: .semibold))
                                .foregroundStyle(.red)
                        }
                    }

                    // Position along wall slider
                    HStack(spacing: 10) {
                        Text("Along Wall")
                            .font(GalleryTheme.body(11, weight: .medium))
                            .foregroundStyle(GalleryTheme.inkSecondary)
                            .frame(width: 68, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { Double(space.artworks[idx].horizontalOffsetMeters) },
                                set: {
                                    space.artworks[idx].horizontalOffsetMeters = Float($0)
                                    persistChanges()
                                }
                            ),
                            in: Double(minPos)...Double(max(minPos + 0.05, maxPos))
                        )
                        .tint(GalleryTheme.accent)
                    }

                    // Height above floor slider
                    HStack(spacing: 10) {
                        Text("Height")
                            .font(GalleryTheme.body(11, weight: .medium))
                            .foregroundStyle(GalleryTheme.inkSecondary)
                            .frame(width: 68, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { Double(space.artworks[idx].centerHeightMeters) },
                                set: {
                                    space.artworks[idx].centerHeightMeters = Float($0)
                                    persistChanges()
                                }
                            ),
                            in: 0.70...Double(max(1.5, space.ceilingHeightMeters - 0.35))
                        )
                        .tint(GalleryTheme.sage)
                    }

                    // Size presets & Frame style
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(CuratorSizePreset.allCases) { preset in
                                let dims = preset.meters
                                let isMatch = abs(art.widthMeters - dims.x) < 0.04
                                Button {
                                    space.artworks[idx].widthMeters = dims.x
                                    space.artworks[idx].heightMeters = dims.y
                                    persistChanges()
                                } label: {
                                    Text(preset.rawValue)
                                        .font(GalleryTheme.metric(11, weight: .semibold))
                                        .foregroundStyle(isMatch ? .white : GalleryTheme.ink)
                                        .padding(.horizontal, 9)
                                        .frame(height: 28)
                                        .background(isMatch ? GalleryTheme.ink : GalleryTheme.surfaceMuted)
                                        .clipShape(Capsule())
                                }
                            }

                            Divider().frame(height: 20)

                            ForEach(ArtFrameStyle.allCases) { style in
                                let active = (art.frameStyleRaw == style.rawValue)
                                Button {
                                    space.artworks[idx].frameStyleRaw = style.rawValue
                                    persistChanges()
                                } label: {
                                    Text(style.rawValue)
                                        .font(GalleryTheme.body(11, weight: .semibold))
                                        .foregroundStyle(active ? .white : GalleryTheme.ink)
                                        .padding(.horizontal, 9)
                                        .frame(height: 28)
                                        .background(active ? GalleryTheme.accent : GalleryTheme.surfaceMuted)
                                        .clipShape(Capsule())
                                }
                            }
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                PhotosPicker(selection: $pickerItems, maxSelectionCount: 10, matching: .images) {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                        Text("Hang Art on \(selectedWall?.label ?? "Wall")")
                    }
                    .font(GalleryTheme.body(14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(GalleryTheme.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                }

                let nonEmptyGroups = savedGroups.filter { !$0.photos.isEmpty }
                if !nonEmptyGroups.isEmpty {
                    Menu {
                        ForEach(nonEmptyGroups) { group in
                            Button("Hang \(group.name) (\(group.photos.count) works)") {
                                applyGroupToSelectedWall(group)
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "square.stack")
                            Text("Groups")
                        }
                        .font(GalleryTheme.body(13, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                        .padding(.horizontal, 12)
                        .frame(height: 44)
                        .background(GalleryTheme.surfaceMuted)
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                        .overlay(RoundedRectangle(cornerRadius: 11).stroke(GalleryTheme.hairline, lineWidth: 1))
                    }
                }

                Button {
                    autoSpaceSelectedWall()
                } label: {
                    Image(systemName: "align.horizontal.center.fill")
                        .font(GalleryTheme.body(15, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                        .frame(width: 44, height: 44)
                        .background(GalleryTheme.surfaceMuted)
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                        .overlay(RoundedRectangle(cornerRadius: 11).stroke(GalleryTheme.hairline, lineWidth: 1))
                }
                .accessibilityLabel("Space wall artworks equally")
            }
        }
    }

    private func loadInitialAssets() {
        savedGroups = WallArtGroupStore().loadGroups()
        for art in space.artworks {
            if artImages[art.photoID] == nil, let img = store.loadArtImage(for: art.photoID) {
                artImages[art.photoID] = img
            }
        }
        if let wall = selectedWall {
            selectedArtID = space.artworks.first(where: { $0.wallID == wall.id })?.id
        }
    }

    private func addArtworksToSelectedWall(_ images: [UIImage]) {
        guard let wall = selectedWall else { return }
        let count = images.count
        let usableLen = max(0.6, wall.lengthMeters)
        let defaultW: Float = min(0.75, max(0.36, usableLen / Float(max(2, count + 1))))
        let defaultH: Float = defaultW * 1.25

        for (i, img) in images.enumerated() {
            let pid = UUID()
            store.saveArtImage(img, for: pid)
            artImages[pid] = img

            let fraction = Float(i + 1) / Float(count + 1)
            let xOffset = usableLen * fraction
            let placed = GalleryPlacedArt(
                id: UUID(),
                wallID: wall.id,
                title: "Piece \(space.artworks.count + 1)",
                photoID: pid,
                horizontalOffsetMeters: xOffset,
                centerHeightMeters: min(1.48, space.ceilingHeightMeters * 0.56),
                widthMeters: defaultW,
                heightMeters: defaultH,
                frameStyleRaw: ArtFrameStyle.galleryBlack.rawValue
            )
            space.artworks.append(placed)
            selectedArtID = placed.id
        }
        persistChanges()
    }

    private func applyGroupToSelectedWall(_ group: ArtPhotoGroup) {
        guard let wall = selectedWall else { return }
        space.artworks.removeAll { $0.wallID == wall.id }
        addArtworksToSelectedWall(group.photos.map(\.image))
    }

    private func autoSpaceSelectedWall() {
        guard let wall = selectedWall else { return }
        let wallIndices = space.artworks.indices
            .filter { space.artworks[$0].wallID == wall.id }
            .sorted { space.artworks[$0].horizontalOffsetMeters < space.artworks[$1].horizontalOffsetMeters }

        if wallIndices.isEmpty, let firstGroup = savedGroups.first(where: { !$0.photos.isEmpty }) {
            addArtworksToSelectedWall(firstGroup.photos.map(\.image))
            return
        }
        guard !wallIndices.isEmpty else { return }

        let totalArtW = wallIndices.reduce(Float(0)) { $0 + space.artworks[$1].widthMeters }
        let n = Float(wallIndices.count)
        let freeSpace = max(0.05 * (n + 1), wall.lengthMeters - totalArtW)
        let equalGap = freeSpace / (n + 1)
        let eyeY = min(1.48, space.ceilingHeightMeters * 0.56)

        var cursorX = equalGap
        for idx in wallIndices {
            let w = space.artworks[idx].widthMeters
            space.artworks[idx].horizontalOffsetMeters = min(wall.lengthMeters - w * 0.5, max(w * 0.5, cursorX + w * 0.5))
            space.artworks[idx].centerHeightMeters = eyeY
            cursorX += w + equalGap
        }
        persistChanges()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func buildRoomReportPDF() -> Data {
        WallArtHangingReportGenerator.generateGalleryRoomReportPDF(
            space: space,
            artImages: artImages,
            unit: .inches,
            hardware: .sawtooth,
            nailDropMeters: ArtHangingHardware.sawtooth.defaultDropMeters
        )
    }

    private func removeSelectedArtwork() {
        guard let idx = selectedArtIndex else { return }
        space.artworks.remove(at: idx)
        selectedArtID = space.artworks.first(where: { $0.wallID == selectedWall?.id })?.id
        persistChanges()
    }

    private func persistChanges() {
        onSave(space)
    }
}

// MARK: - SceneKit Clean Flat-Plane Architectural Renderer

private struct CuratorShareURL: Identifiable {
    let id = UUID()
    let url: URL
}

private struct CuratorShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct GalleryRoomSceneRepresentable: UIViewRepresentable {
    let space: GallerySpace
    let selectedWallID: UUID?
    let selectedArtID: UUID?
    let viewMode: CuratorViewMode
    let artImages: [UUID: UIImage]
    let resetCameraTrigger: Int
    let onSelectArt: (UUID) -> Void
    let onSelectWall: (UUID) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: GalleryRoomSceneRepresentable
        var lastViewMode: CuratorViewMode?
        var lastFocusedWallID: UUID?
        var lastResetTrigger: Int = 0
        let cameraNode = SCNNode()
        let roomRootNode = SCNNode()

        // Smooth camera orbit / 2-finger whole-model translation / pinch zoom state
        var target = SIMD3<Float>(0, 1.0, 0)
        var yaw: Float = 0.0
        var pitch: Float = 0.45
        var distance: Float = 4.5
        weak var twoFingerPan: UIPanGestureRecognizer?
        weak var pinchGesture: UIPinchGestureRecognizer?

        init(_ parent: GalleryRoomSceneRepresentable) {
            self.parent = parent
        }

        func applyCamera(animated: Bool) {
            let clampedPitch = max(0.06, min(1.48, pitch))
            pitch = clampedPitch
            distance = max(0.55, min(18.0, distance))

            let horiz = distance * cosf(clampedPitch)
            let camPos = SIMD3<Float>(
                target.x + horiz * sinf(yaw),
                target.y + distance * sinf(clampedPitch),
                target.z + horiz * cosf(yaw)
            )

            SCNTransaction.begin()
            SCNTransaction.animationDuration = animated ? 0.38 : 0.0
            cameraNode.simdPosition = camPos
            cameraNode.simdLook(at: target)
            SCNTransaction.commit()
        }

        @objc func handleOneFingerOrbit(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            let delta = gesture.translation(in: view)
            gesture.setTranslation(.zero, in: view)
            yaw -= Float(delta.x) * 0.0085
            pitch += Float(delta.y) * 0.0065
            applyCamera(animated: false)
        }

        @objc func handleTwoFingerMoveModel(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            let delta = gesture.translation(in: view)
            gesture.setTranslation(.zero, in: view)

            let camRight = SIMD3<Float>(cosf(yaw), 0, -sinf(yaw))
            let camForward = SIMD3<Float>(-sinf(yaw), 0, -cosf(yaw))
            let scale = max(0.0012, distance * 0.0022)
            target -= camRight * Float(delta.x) * scale
            target += camForward * Float(delta.y) * scale
            applyCamera(animated: false)
        }

        @objc func handlePinchZoom(_ gesture: UIPinchGestureRecognizer) {
            let s = Float(gesture.scale)
            gesture.scale = 1.0
            guard abs(s - 1.0) > 0.012 else { return }
            distance = max(0.55, min(18.0, distance / max(0.25, s)))
            applyCamera(animated: false)
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let scnView = gesture.view as? SCNView else { return }
            let loc = gesture.location(in: scnView)
            let hits = scnView.hitTest(loc, options: nil)
            for hit in hits {
                var node: SCNNode? = hit.node
                while let n = node {
                    if let name = n.name {
                        if let uuid = UUID(uuidString: name) {
                            parent.onSelectArt(uuid)
                            return
                        }
                        if name.hasPrefix("wall:"),
                           let wallUUID = UUID(uuidString: String(name.dropFirst(5))) {
                            parent.onSelectWall(wallUUID)
                            return
                        }
                    }
                    node = n.parent
                }
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            let isPairA = (gestureRecognizer === twoFingerPan && otherGestureRecognizer === pinchGesture)
            let isPairB = (gestureRecognizer === pinchGesture && otherGestureRecognizer === twoFingerPan)
            return isPairA || isPairB
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero)
        let scene = SCNScene()
        scene.background.contents = UIColor(red: 0.945, green: 0.935, blue: 0.915, alpha: 1.0)

        let cam = SCNCamera()
        cam.zNear = 0.05
        cam.zFar = 80.0
        cam.fieldOfView = 52
        context.coordinator.cameraNode.camera = cam
        scene.rootNode.addChildNode(context.coordinator.cameraNode)

        let ambient = SCNNode()
        let ambLight = SCNLight()
        ambLight.type = .ambient
        ambLight.intensity = 750
        ambLight.color = UIColor(red: 0.99, green: 0.97, blue: 0.94, alpha: 1.0)
        ambient.light = ambLight
        scene.rootNode.addChildNode(ambient)

        let keyLight = SCNNode()
        let dir = SCNLight()
        dir.type = .directional
        dir.intensity = 520
        dir.castsShadow = false
        keyLight.light = dir
        keyLight.simdPosition = SIMD3<Float>(2.5, 6.0, 3.0)
        keyLight.simdLook(at: SIMD3<Float>(0, 1.0, 0))
        scene.rootNode.addChildNode(keyLight)

        scene.rootNode.addChildNode(context.coordinator.roomRootNode)
        view.scene = scene
        view.pointOfView = context.coordinator.cameraNode
        view.allowsCameraControl = false
        view.antialiasingMode = .multisampling4X

        let orbitPan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleOneFingerOrbit(_:)))
        orbitPan.minimumNumberOfTouches = 1
        orbitPan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(orbitPan)

        let twoPan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTwoFingerMoveModel(_:)))
        twoPan.minimumNumberOfTouches = 2
        twoPan.maximumNumberOfTouches = 2
        twoPan.delegate = context.coordinator
        context.coordinator.twoFingerPan = twoPan
        view.addGestureRecognizer(twoPan)

        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinchZoom(_:)))
        pinch.delegate = context.coordinator
        context.coordinator.pinchGesture = pinch
        view.addGestureRecognizer(pinch)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)

        rebuildScene(in: context.coordinator)
        updateCamera(in: context.coordinator, animated: false)
        return view
    }

    func updateUIView(_ uiView: SCNView, context: Context) {
        context.coordinator.parent = self
        uiView.allowsCameraControl = false
        rebuildScene(in: context.coordinator)
        let shouldReset = context.coordinator.lastResetTrigger != resetCameraTrigger
        let modeChanged = context.coordinator.lastViewMode != viewMode
        let wallChanged = (viewMode == .focusWall && context.coordinator.lastFocusedWallID != selectedWallID)
        if shouldReset || modeChanged || wallChanged {
            context.coordinator.lastResetTrigger = resetCameraTrigger
            updateCamera(in: context.coordinator, animated: true)
        }
    }

    private func updateCamera(in coord: Coordinator, animated: Bool) {
        coord.lastViewMode = viewMode
        coord.lastFocusedWallID = selectedWallID

        if viewMode == .focusWall,
           let wall = space.walls.first(where: { $0.id == selectedWallID }) ?? space.walls.first {
            let mid2 = wall.center2D
            let n2 = wall.inwardNormal2D
            let dist = max(2.0, min(5.5, wall.lengthMeters * 0.85))
            let eyeY = min(wall.heightMeters * 0.56, 1.48)
            coord.target = SIMD3<Float>(mid2.x, eyeY * 0.95, mid2.y)
            coord.distance = dist
            coord.yaw = atan2f(n2.x, n2.y)
            coord.pitch = 0.08
        } else {
            let maxSpan = max(3.5, max(space.boundingWidthMeters, space.boundingLengthMeters))
            coord.target = SIMD3<Float>(0, space.ceilingHeightMeters * 0.35, 0)
            coord.distance = maxSpan * 1.45
            coord.yaw = 0.0
            coord.pitch = 0.58
        }
        coord.applyCamera(animated: animated)
    }

    private func rebuildScene(in coord: Coordinator) {
        let root = coord.roomRootNode
        root.childNodes.forEach { $0.removeFromParentNode() }

        // 1. Clean warm-oak Floor Slab
        let floorW = CGFloat(max(2.5, space.boundingWidthMeters + 0.4))
        let floorL = CGFloat(max(2.5, space.boundingLengthMeters + 0.4))
        let floorBox = SCNBox(width: floorW, height: 0.04, length: floorL, chamferRadius: 0.0)
        let floorMat = SCNMaterial()
        floorMat.diffuse.contents = UIColor(red: 0.84, green: 0.78, blue: 0.69, alpha: 1.0)
        floorMat.roughness.contents = 0.85
        floorBox.materials = [floorMat]
        let floorNode = SCNNode(geometry: floorBox)
        floorNode.simdPosition = SIMD3<Float>(0, -0.02, 0)
        root.addChildNode(floorNode)

        // 2. Crisp Flat Architectural Walls (single-sided interior plane + top sill trim)
        for wall in space.walls {
            let wallLen = CGFloat(max(0.4, wall.lengthMeters))
            let wallH = CGFloat(max(1.8, wall.heightMeters))
            let isSelected = (wall.id == selectedWallID)

            let tx = wall.tangent2D.x
            let tz = wall.tangent2D.y
            let nx = wall.inwardNormal2D.x
            let nz = wall.inwardNormal2D.y

            let wallContainer = SCNNode()
            var xform = matrix_identity_float4x4
            xform.columns.0 = SIMD4<Float>(tx, 0, tz, 0)
            xform.columns.1 = SIMD4<Float>(0, 1, 0, 0)
            xform.columns.2 = SIMD4<Float>(nx, 0, nz, 0)
            xform.columns.3 = SIMD3<Float>(wall.center2D.x, Float(wallH * 0.5), wall.center2D.y).asSIMD4(w: 1)
            wallContainer.simdTransform = xform

            // Single-sided inner gallery surface so dollhouse view sees cleanly into the room!
            let innerPlane = SCNPlane(width: wallLen, height: wallH)
            let wallMat = SCNMaterial()
            wallMat.diffuse.contents = isSelected
                ? UIColor(red: 0.99, green: 0.985, blue: 0.975, alpha: 1.0)
                : UIColor(red: 0.955, green: 0.948, blue: 0.935, alpha: 1.0)
            wallMat.roughness.contents = 0.92
            wallMat.isDoubleSided = false
            innerPlane.materials = [wallMat]
            let innerNode = SCNNode(geometry: innerPlane)
            innerNode.name = "wall:\(wall.id.uuidString)"
            wallContainer.addChildNode(innerNode)

            // Architectural top outline beam so footprint stays crisp from above
            let topCap = SCNBox(width: wallLen, height: 0.035, length: 0.06, chamferRadius: 0.0)
            let capMat = SCNMaterial()
            capMat.diffuse.contents = isSelected
                ? UIColor(red: 0.722, green: 0.365, blue: 0.231, alpha: 1.0)
                : UIColor(red: 0.30, green: 0.29, blue: 0.27, alpha: 1.0)
            topCap.materials = [capMat]
            let capNode = SCNNode(geometry: topCap)
            capNode.simdPosition = SIMD3<Float>(0, Float(wallH * 0.5), -0.025)
            wallContainer.addChildNode(capNode)

            // Floating double-sided wall label above top rail so user always knows which wall is which
            let signImg = makeWallSignTexture(
                label: "\(wall.label) · \(String(format: "%.1fft", wall.lengthMeters * 3.28084))",
                isSelected: isSelected
            )
            let signPlane = SCNPlane(width: 0.85, height: 0.22)
            let signMat = SCNMaterial()
            signMat.diffuse.contents = signImg
            signMat.lightingModel = .constant
            signMat.isDoubleSided = true
            signPlane.materials = [signMat]
            let signNode = SCNNode(geometry: signPlane)
            signNode.name = "wall:\(wall.id.uuidString)"
            signNode.simdPosition = SIMD3<Float>(0, Float(wallH * 0.5) + 0.16, 0.0)
            let billboard = SCNBillboardConstraint()
            billboard.freeAxes = [.Y]
            signNode.constraints = [billboard]
            wallContainer.addChildNode(signNode)

            // Placed Artworks mounted flush onto this wall's local interior plane
            for art in space.artworks where art.wallID == wall.id {
                let artNode = buildCuratorArtNode(
                    art: art,
                    wallLength: wall.lengthMeters,
                    wallHeight: wall.heightMeters,
                    isSelected: (art.id == selectedArtID)
                )
                wallContainer.addChildNode(artNode)
            }

            root.addChildNode(wallContainer)
        }

        // 3. Simplified Straight-Edge Obstructions (tables, desks, chairs, counters)
        for obs in space.obstructions {
            let obsW = CGFloat(max(0.20, obs.widthMeters))
            let obsD = CGFloat(max(0.20, obs.depthMeters))
            let obsH = CGFloat(max(0.18, obs.heightMeters))

            let obsBox = SCNBox(width: obsW, height: obsH, length: obsD, chamferRadius: 0.006)
            let sideMat = SCNMaterial()
            sideMat.diffuse.contents = UIColor(red: 0.80, green: 0.77, blue: 0.71, alpha: 0.94)
            sideMat.roughness.contents = 0.88
            let topMat = SCNMaterial()
            topMat.diffuse.contents = UIColor(red: 0.87, green: 0.84, blue: 0.79, alpha: 0.96)
            topMat.roughness.contents = 0.75
            // SCNBox material order: front, right, back, left, top, bottom
            obsBox.materials = [sideMat, sideMat, sideMat, sideMat, topMat, sideMat]

            let obsNode = SCNNode(geometry: obsBox)
            obsNode.simdPosition = SIMD3<Float>(obs.center2D.x, Float(obsH * 0.5), obs.center2D.y)
            obsNode.eulerAngles.y = obs.yawRadians

            // Crisp top label so furniture obstructions are immediately identifiable
            let lblPlane = SCNPlane(width: min(obsW * 0.85, 0.55), height: 0.14)
            let lblMat = SCNMaterial()
            lblMat.diffuse.contents = makeWallSignTexture(label: obs.label, isSelected: false)
            lblMat.lightingModel = .constant
            lblMat.isDoubleSided = true
            lblPlane.materials = [lblMat]
            let lblNode = SCNNode(geometry: lblPlane)
            lblNode.simdPosition = SIMD3<Float>(0, Float(obsH * 0.5) + 0.09, 0)
            let bill = SCNBillboardConstraint()
            bill.freeAxes = [.Y]
            lblNode.constraints = [bill]
            obsNode.addChildNode(lblNode)

            root.addChildNode(obsNode)
        }
    }

    private func buildCuratorArtNode(
        art: GalleryPlacedArt,
        wallLength: Float,
        wallHeight: Float,
        isSelected: Bool
    ) -> SCNNode {
        let holder = SCNNode()
        holder.name = art.id.uuidString

        let localX = art.horizontalOffsetMeters - wallLength * 0.5
        let localY = art.centerHeightMeters - wallHeight * 0.5
        holder.simdPosition = SIMD3<Float>(localX, localY, 0.015)

        let w = CGFloat(max(0.15, art.widthMeters))
        let h = CGFloat(max(0.15, art.heightMeters))
        let img = artImages[art.photoID]
        let style = ArtFrameStyle(rawValue: art.frameStyleRaw) ?? .galleryBlack

        // Soft shadow backing
        let shadowPlane = SCNPlane(width: w + CGFloat(0.05), height: h + CGFloat(0.05))
        let shadowMat = SCNMaterial()
        shadowMat.diffuse.contents = UIColor.black.withAlphaComponent(0.28)
        shadowMat.lightingModel = .constant
        shadowPlane.materials = [shadowMat]
        let shadowNode = SCNNode(geometry: shadowPlane)
        shadowNode.simdPosition = SIMD3<Float>(0.008, -0.012, -0.008)
        holder.addChildNode(shadowNode)

        if isSelected {
            let selPlane = SCNPlane(width: w + CGFloat(0.08), height: h + CGFloat(0.08))
            let selMat = SCNMaterial()
            selMat.diffuse.contents = UIColor(red: 0.722, green: 0.365, blue: 0.231, alpha: 0.85)
            selMat.lightingModel = .constant
            selPlane.materials = [selMat]
            let selNode = SCNNode(geometry: selPlane)
            selNode.simdPosition = SIMD3<Float>(0, 0, -0.006)
            holder.addChildNode(selNode)
        }

        let innerW = (style == .museumMat) ? w * CGFloat(0.74) : w
        let innerH = (style == .museumMat) ? h * CGFloat(0.74) : h

        if style == .museumMat {
            let matPlane = SCNPlane(width: w, height: h)
            let matMat = SCNMaterial()
            matMat.diffuse.contents = UIColor(red: 0.97, green: 0.96, blue: 0.93, alpha: 1.0)
            matPlane.materials = [matMat]
            let matNode = SCNNode(geometry: matPlane)
            matNode.simdPosition = SIMD3<Float>(0, 0, 0.001)
            holder.addChildNode(matNode)
        }

        let artPlane = SCNPlane(width: innerW, height: innerH)
        let artMat = SCNMaterial()
        artMat.diffuse.contents = img ?? UIColor(red: 0.722, green: 0.365, blue: 0.231, alpha: 1.0)
        artMat.roughness.contents = 0.60
        artPlane.materials = [artMat]
        let artNode = SCNNode(geometry: artPlane)
        artNode.simdPosition = SIMD3<Float>(0, 0, 0.005)
        holder.addChildNode(artNode)

        if style != .frameless {
            let t = max(CGFloat(0.018), min(w, h) * CGFloat(0.045))
            let frameMat = SCNMaterial()
            frameMat.diffuse.contents = (style == .warmOak)
                ? UIColor(red: 0.56, green: 0.39, blue: 0.22, alpha: 1.0)
                : UIColor(white: 0.09, alpha: 1.0)

            let hBar = SCNBox(width: w + t * 2, height: t, length: 0.03, chamferRadius: 0.001)
            hBar.materials = [frameMat]
            let topBar = SCNNode(geometry: hBar)
            topBar.simdPosition = SIMD3<Float>(0, Float((h + t) * 0.5), 0.012)
            let botBar = SCNNode(geometry: hBar)
            botBar.simdPosition = SIMD3<Float>(0, -Float((h + t) * 0.5), 0.012)

            let vBar = SCNBox(width: t, height: h, length: 0.03, chamferRadius: 0.001)
            vBar.materials = [frameMat]
            let leftBar = SCNNode(geometry: vBar)
            leftBar.simdPosition = SIMD3<Float>(-Float((w + t) * 0.5), 0, 0.012)
            let rightBar = SCNNode(geometry: vBar)
            rightBar.simdPosition = SIMD3<Float>(Float((w + t) * 0.5), 0, 0.012)

            holder.addChildNode(topBar)
            holder.addChildNode(botBar)
            holder.addChildNode(leftBar)
            holder.addChildNode(rightBar)
        }

        return holder
    }

    private func makeWallSignTexture(label: String, isSelected: Bool) -> UIImage {
        let sz = CGSize(width: 340, height: 88)
        let renderer = UIGraphicsImageRenderer(size: sz)
        return renderer.image { ctx in
            let bg = isSelected
                ? UIColor(red: 0.722, green: 0.365, blue: 0.231, alpha: 0.96)
                : UIColor(red: 0.12, green: 0.12, blue: 0.11, alpha: 0.88)
            bg.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: sz).insetBy(dx: 4, dy: 4), cornerRadius: 20).fill()

            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 30, weight: .bold),
                .foregroundColor: UIColor.white
            ]
            let str = label as NSString
            let textSz = str.size(withAttributes: attrs)
            str.draw(at: CGPoint(x: (sz.width - textSz.width) * 0.5, y: (sz.height - textSz.height) * 0.5), withAttributes: attrs)
        }
    }
}

private extension SIMD3 where Scalar == Float {
    func asSIMD4(w: Float) -> SIMD4<Float> {
        SIMD4<Float>(x, y, z, w)
    }
}
