import ARKit
import PhotosUI
import SwiftUI
import UIKit

struct ArtCatalogView: View {
    let onClose: () -> Void

    @State private var store = ArtCatalogStore()
    @State private var document = ArtCatalogDocument()
    @State private var images: [UUID: UIImage] = [:]
    @State private var unit: ArtMeasurementUnit = .inches
    @State private var selectedRoomFilter: String = "All"
    @State private var showWallMapCard = true

    @State private var showWalkScanner = false
    @State private var walkInitialRoom: String = "Main Room"
    @State private var viewerSelectionID: UUID?
    @State private var editingItem: CatalogArtworkItem?
    @State private var showExportSheet = false
    @State private var showPhotoLibraryAdd = false
    @State private var showCameraAdd = false
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var roomPendingDelete: String?

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    private var roomNames: [String] {
        let names = Set(document.items.map(\.roomName).filter { !$0.isEmpty } + document.walls.map(\.roomName).filter { !$0.isEmpty })
        return ["All"] + names.sorted()
    }

    private var filteredItems: [CatalogArtworkItem] {
        guard selectedRoomFilter != "All" else { return document.items }
        return document.items.filter { $0.roomName == selectedRoomFilter }
    }

    private var filteredWalls: [CatalogWallSegment] {
        guard selectedRoomFilter != "All" else { return document.walls }
        return document.walls.filter { $0.roomName == selectedRoomFilter }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                GalleryTheme.canvas.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        headerBar
                        actionButtonsRow

                        if roomNames.count > 1 {
                            roomFilterStrip
                        }

                        if selectedRoomFilter != "All" {
                            selectedRoomActionsBar(room: selectedRoomFilter)
                        }

                        if showWallMapCard && (!filteredWalls.isEmpty || filteredItems.contains(where: { $0.mapPosition2D != nil })) {
                            wallMapPreviewCard
                        }

                        if filteredItems.isEmpty {
                            emptyCatalogCard
                        } else {
                            LazyVGrid(columns: columns, spacing: 12) {
                                ForEach(Array(filteredItems.enumerated()), id: \.element.id) { idx, item in
                                    catalogGridCard(item, indexNumber: idx + 1)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .onAppear(perform: reloadCatalog)
            .fullScreenCover(isPresented: $showWalkScanner) {
                ArtCatalogWalkScanView(
                    store: store,
                    initialRoomName: walkInitialRoom,
                    existingWalls: document.walls
                ) {
                    showWalkScanner = false
                    reloadCatalog()
                }
            }
            .fullScreenCover(isPresented: Binding(
                get: { viewerSelectionID != nil },
                set: { if !$0 { viewerSelectionID = nil } }
            )) {
                CatalogFullScreenViewer(
                    items: filteredItems,
                    images: images,
                    unit: unit,
                    initialID: viewerSelectionID ?? filteredItems.first?.id,
                    onClose: { viewerSelectionID = nil },
                    onSaveEdit: { updated, newImg in
                        applyItemEdit(updated, newImage: newImg)
                    },
                    onDelete: { id in
                        deleteItem(id)
                    }
                )
            }
            .sheet(item: $editingItem) { item in
                CatalogArtworkEditorSheet(
                    initialItem: item,
                    initialImage: images[item.id],
                    unit: unit,
                    onSave: { updated, newImg in
                        applyItemEdit(updated, newImage: newImg)
                        editingItem = nil
                    },
                    onDelete: { id in
                        deleteItem(id)
                        editingItem = nil
                    }
                )
            }
            .sheet(isPresented: $showExportSheet) {
                CatalogExportSheet(
                    items: filteredItems,
                    walls: filteredWalls,
                    images: images,
                    initialTitle: selectedRoomFilter == "All" ? "Gallery Art Catalog" : "\(selectedRoomFilter) Art Catalog",
                    unit: unit
                )
            }
            .alert("Delete Room \"\(roomPendingDelete ?? "")\"?", isPresented: Binding(
                get: { roomPendingDelete != nil },
                set: { if !$0 { roomPendingDelete = nil } }
            )) {
                Button("Delete Room", role: .destructive) {
                    if let room = roomPendingDelete {
                        store.deleteRoom(room)
                        if selectedRoomFilter == room {
                            selectedRoomFilter = "All"
                        }
                        reloadCatalog()
                    }
                    roomPendingDelete = nil
                }
                Button("Cancel", role: .cancel) { roomPendingDelete = nil }
            } message: {
                Text("This permanently deletes all cataloged artworks, photos, and mapped walls in this room.")
            }
            .photosPicker(isPresented: $showPhotoLibraryAdd, selection: $pickerItems, maxSelectionCount: 10, matching: .images)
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
                        addManualImages(loaded, source: "Photos")
                    }
                    pickerItems = []
                }
            }
            .fullScreenCover(isPresented: $showCameraAdd) {
                CatalogCameraPicker { img in
                    showCameraAdd = false
                    if let img {
                        addManualImages([img], source: "Camera")
                    }
                }
            }
        }
        .preferredColorScheme(.light)
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Button(action: onClose) {
                Image(systemName: "chevron.left")
                    .font(GalleryTheme.body(15, weight: .semibold))
                    .foregroundStyle(GalleryTheme.ink)
                    .frame(width: 36, height: 36)
                    .background(GalleryTheme.surface)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(GalleryTheme.hairline, lineWidth: 1))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Art Catalog")
                    .font(GalleryTheme.title(24, weight: .semibold))
                    .foregroundStyle(GalleryTheme.ink)
                Text("\(document.items.count) work(s) · \(document.walls.count) mapped wall(s)")
                    .font(GalleryTheme.metric(12, weight: .medium))
                    .foregroundStyle(GalleryTheme.inkSecondary)
            }

            Spacer()

            Button {
                unit = (unit == .inches) ? .centimeters : .inches
            } label: {
                Text(unit.shortLabel.uppercased())
                    .font(GalleryTheme.metric(12, weight: .bold))
                    .foregroundStyle(GalleryTheme.ink)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(GalleryTheme.surface)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(GalleryTheme.hairline, lineWidth: 1))
            }
        }
    }

    private var actionButtonsRow: some View {
        HStack(spacing: 10) {
            Button {
                walkInitialRoom = (selectedRoomFilter == "All") ? "Main Room" : selectedRoomFilter
                showWalkScanner = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "figure.walk.motion")
                    Text("Walk & Scan Art")
                }
                .font(GalleryTheme.body(14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(GalleryTheme.accent)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            Menu {
                Button {
                    showPhotoLibraryAdd = true
                } label: {
                    Label("Add from Photos", systemImage: "photo.on.rectangle")
                }

                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button {
                        showCameraAdd = true
                    } label: {
                        Label("Take Photo of Art", systemImage: "camera")
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                    Text("Add")
                }
                .font(GalleryTheme.body(14, weight: .semibold))
                .foregroundStyle(GalleryTheme.ink)
                .padding(.horizontal, 14)
                .frame(height: 46)
                .background(GalleryTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(GalleryTheme.hairline, lineWidth: 1))
            }

            Button {
                showExportSheet = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "doc.richtext")
                    Text("Export")
                }
                .font(GalleryTheme.body(14, weight: .semibold))
                .foregroundStyle(GalleryTheme.sage)
                .padding(.horizontal, 14)
                .frame(height: 46)
                .background(GalleryTheme.sage.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(GalleryTheme.sage.opacity(0.35), lineWidth: 1))
            }
            .disabled(document.items.isEmpty)
        }
    }

    private var roomFilterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(roomNames, id: \.self) { room in
                    let isSel = (selectedRoomFilter == room)
                    Button {
                        selectedRoomFilter = room
                    } label: {
                        Text(room)
                            .font(GalleryTheme.body(12, weight: .semibold))
                            .foregroundStyle(isSel ? .white : GalleryTheme.ink)
                            .padding(.horizontal, 12)
                            .frame(height: 30)
                            .background(isSel ? GalleryTheme.ink : GalleryTheme.surface)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(isSel ? GalleryTheme.ink : GalleryTheme.hairline, lineWidth: 1))
                    }
                    .contextMenu {
                        if room != "All" {
                            Button {
                                walkInitialRoom = room
                                showWalkScanner = true
                            } label: {
                                Label("Resume Scanning \(room)", systemImage: "play.circle")
                            }
                            Button(role: .destructive) {
                                roomPendingDelete = room
                            } label: {
                                Label("Delete Room", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
    }

    private func selectedRoomActionsBar(room: String) -> some View {
        HStack(spacing: 8) {
            Button {
                walkInitialRoom = room
                showWalkScanner = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "play.circle.fill")
                    Text("Resume Scanning \(room)")
                }
                .font(GalleryTheme.body(12, weight: .semibold))
                .foregroundStyle(GalleryTheme.ink)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(GalleryTheme.surface)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(GalleryTheme.hairline, lineWidth: 1))
            }

            Spacer()

            Button {
                roomPendingDelete = room
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "trash")
                    Text("Delete Room")
                }
                .font(GalleryTheme.body(12, weight: .semibold))
                .foregroundStyle(.red)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .background(Color.red.opacity(0.08))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.red.opacity(0.25), lineWidth: 1))
            }
        }
    }

    private var wallMapPreviewCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("MAPPED WALLS & LOCATIONS")
                    .font(GalleryTheme.body(11, weight: .semibold))
                    .foregroundStyle(GalleryTheme.inkSecondary)
                Spacer()
                Text("\(filteredWalls.count) walls")
                    .font(GalleryTheme.metric(11, weight: .medium))
                    .foregroundStyle(GalleryTheme.accent)
            }

            Canvas { context, size in
                let walls = filteredWalls
                let pts = walls.flatMap { [$0.start2D, $0.end2D] } + filteredItems.compactMap(\.mapPosition2D)
                guard !pts.isEmpty else { return }

                let minX = pts.map(\.x).min() ?? -2
                let maxX = pts.map(\.x).max() ?? 2
                let minZ = pts.map(\.y).min() ?? -2
                let maxZ = pts.map(\.y).max() ?? 2
                let spanX = max(1.2, maxX - minX)
                let spanZ = max(1.2, maxZ - minZ)
                let pad: CGFloat = 24
                let scale = min((size.width - pad * 2) / CGFloat(spanX), (size.height - pad * 2) / CGFloat(spanZ))
                let midX = (minX + maxX) * 0.5
                let midZ = (minZ + maxZ) * 0.5

                func toPt(_ p: SIMD2<Float>) -> CGPoint {
                    CGPoint(
                        x: size.width * 0.5 + CGFloat(p.x - midX) * scale,
                        y: size.height * 0.5 + CGFloat(p.y - midZ) * scale
                    )
                }

                for wall in walls {
                    var path = Path()
                    path.move(to: toPt(wall.start2D))
                    path.addLine(to: toPt(wall.end2D))
                    context.stroke(path, with: .color(GalleryTheme.ink), lineWidth: 3)
                    let lblPt = toPt(wall.center2D - wall.normal2D * 0.25)
                    context.draw(
                        Text(wall.label).font(GalleryTheme.metric(9, weight: .bold)).foregroundColor(GalleryTheme.inkSecondary),
                        at: lblPt
                    )
                }

                for (i, item) in filteredItems.enumerated() {
                    guard let pos = item.mapPosition2D else { continue }
                    let c = toPt(pos)
                    let circle = Path(ellipseIn: CGRect(x: c.x - 8, y: c.y - 8, width: 16, height: 16))
                    context.fill(circle, with: .color(GalleryTheme.accent))
                    context.draw(
                        Text("\(i + 1)").font(GalleryTheme.metric(9, weight: .bold)).foregroundColor(.white),
                        at: c
                    )
                }
            }
            .frame(height: 130)
            .background(GalleryTheme.surfaceMuted)
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .padding(12)
        .background(GalleryTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(GalleryTheme.hairline, lineWidth: 1))
    }

    private func catalogGridCard(_ item: CatalogArtworkItem, indexNumber: Int) -> some View {
        Button {
            viewerSelectionID = item.id
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topLeading) {
                    if let img = images[item.id] {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity)
                            .frame(height: 152)
                            .background(GalleryTheme.surfaceMuted)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    } else {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(GalleryTheme.surfaceMuted)
                            .frame(height: 152)
                            .overlay {
                                Image(systemName: "photo")
                                    .foregroundStyle(GalleryTheme.inkSecondary)
                            }
                    }

                    Text("#\(indexNumber)")
                        .font(GalleryTheme.metric(10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(GalleryTheme.ink.opacity(0.85))
                        .clipShape(Capsule())
                        .padding(6)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(GalleryTheme.title(15, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                        .lineLimit(1)

                    if !item.artist.isEmpty {
                        Text(item.artworkDate.isEmpty ? item.artist : "\(item.artist) · \(item.artworkDate)")
                            .font(GalleryTheme.body(11, weight: .medium))
                            .foregroundStyle(GalleryTheme.inkSecondary)
                            .lineLimit(1)
                    }

                    Text(unit.formatDimensions(width: item.widthMeters, height: item.heightMeters))
                        .font(GalleryTheme.metric(12, weight: .bold))
                        .foregroundStyle(GalleryTheme.accent)

                    Text("\(item.roomName) · \(item.wallLabel)")
                        .font(GalleryTheme.body(11, weight: .regular))
                        .foregroundStyle(GalleryTheme.inkSecondary)
                        .lineLimit(1)
                }
            }
            .padding(10)
            .background(GalleryTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(GalleryTheme.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                viewerSelectionID = item.id
            } label: {
                Label("Open Viewer", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            Button {
                editingItem = item
            } label: {
                Label("Edit / Swap Photo", systemImage: "pencil")
            }
            Button(role: .destructive) {
                deleteItem(item.id)
            } label: {
                Label("Remove from Catalog", systemImage: "trash")
            }
        }
    }

    private var emptyCatalogCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "books.vertical")
                .font(GalleryTheme.body(30, weight: .light))
                .foregroundStyle(GalleryTheme.accent)
            Text("Build Your Gallery Catalog")
                .font(GalleryTheme.title(20, weight: .semibold))
                .foregroundStyle(GalleryTheme.ink)
            Text("Tap any artwork as you walk through rooms to mark, crop, measure, and map it across Wall A, Wall B, Wall C… or add photos anytime.")
                .font(GalleryTheme.body(13, weight: .regular))
                .foregroundStyle(GalleryTheme.inkSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(GalleryTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(GalleryTheme.hairline, lineWidth: 1))
    }

    private func reloadCatalog() {
        let doc = store.loadDocument()
        document = doc
        var loaded: [UUID: UIImage] = [:]
        for item in doc.items {
            if let img = store.loadImage(for: item.id) {
                loaded[item.id] = img
            }
        }
        images = loaded
        if selectedRoomFilter != "All" && !roomNames.contains(selectedRoomFilter) {
            selectedRoomFilter = "All"
        }
    }

    private func applyItemEdit(_ updated: CatalogArtworkItem, newImage: UIImage?) {
        if let idx = document.items.firstIndex(where: { $0.id == updated.id }) {
            document.items[idx] = updated
        }
        if let newImage {
            store.saveImage(newImage, for: updated.id, overwrite: true)
            images[updated.id] = newImage
        }
        store.saveDocument(document)
    }

    private func addManualImages(_ newImages: [UIImage], source: String) {
        let targetRoom = (selectedRoomFilter == "All") ? "Gallery" : selectedRoomFilter
        var created: [CatalogArtworkItem] = []
        var imageMap: [UUID: UIImage] = [:]
        let now = Date()

        for (i, img) in newImages.enumerated() {
            let aspect = Float(img.size.width / max(1, img.size.height))
            let wM: Float = 0.4572
            let hM = max(0.15, min(1.5, wM / max(0.3, min(3.0, aspect))))
            let id = UUID()
            let item = CatalogArtworkItem(
                id: id,
                title: "Added Artwork \(document.items.count + i + 1)",
                artist: "",
                artworkDate: "",
                notes: "",
                roomName: targetRoom,
                wallLabel: "Wall A",
                widthMeters: wM,
                heightMeters: hM,
                mapPosition2D: nil,
                captureQualityScore: 1.0,
                createdAt: now,
                scannedAt: now,
                source: source
            )
            created.append(item)
            imageMap[id] = img
        }
        _ = store.mergeSession(items: created, images: imageMap, walls: [])
        reloadCatalog()
    }

    private func deleteItem(_ id: UUID) {
        store.deleteItem(id)
        reloadCatalog()
    }
}

// MARK: - Slick Full-Screen Swipeable Catalog Viewer

private struct CatalogFullScreenViewer: View {
    let items: [CatalogArtworkItem]
    let images: [UUID: UIImage]
    let unit: ArtMeasurementUnit
    let onClose: () -> Void
    let onSaveEdit: (CatalogArtworkItem, UIImage?) -> Void
    let onDelete: (UUID) -> Void

    @State private var currentID: UUID
    @State private var editingItem: CatalogArtworkItem?
    @State private var zoomScale: CGFloat = 1.0

    init(
        items: [CatalogArtworkItem],
        images: [UUID: UIImage],
        unit: ArtMeasurementUnit,
        initialID: UUID?,
        onClose: @escaping () -> Void,
        onSaveEdit: @escaping (CatalogArtworkItem, UIImage?) -> Void,
        onDelete: @escaping (UUID) -> Void
    ) {
        self.items = items
        self.images = images
        self.unit = unit
        self.onClose = onClose
        self.onSaveEdit = onSaveEdit
        self.onDelete = onDelete
        _currentID = State(initialValue: initialID ?? items.first?.id ?? UUID())
    }

    private var currentItem: CatalogArtworkItem? {
        items.first(where: { $0.id == currentID }) ?? items.first
    }

    private var currentIndex: Int {
        guard let item = currentItem,
              let idx = items.firstIndex(where: { $0.id == item.id }) else { return 0 }
        return idx
    }

    var body: some View {
        ZStack {
            GalleryTheme.canvas.ignoresSafeArea()

            if items.isEmpty {
                VStack(spacing: 12) {
                    Text("No artworks left in catalog")
                        .font(GalleryTheme.title(18, weight: .semibold))
                    Button("Close", action: onClose)
                        .foregroundStyle(GalleryTheme.accent)
                }
            } else {
                VStack(spacing: 0) {
                    // Clean direct top bar
                    HStack(spacing: 10) {
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                                .font(GalleryTheme.body(14, weight: .semibold))
                                .foregroundStyle(GalleryTheme.ink)
                                .frame(width: 36, height: 36)
                                .background(GalleryTheme.surface)
                                .clipShape(Circle())
                                .overlay(Circle().stroke(GalleryTheme.hairline, lineWidth: 1))
                        }

                        Spacer()

                        Text("\(currentIndex + 1) of \(items.count)")
                            .font(GalleryTheme.metric(13, weight: .semibold))
                            .foregroundStyle(GalleryTheme.ink)
                            .padding(.horizontal, 12)
                            .frame(height: 30)
                            .background(GalleryTheme.surface)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(GalleryTheme.hairline, lineWidth: 1))

                        Spacer()

                        if let cur = currentItem {
                            Button {
                                editingItem = cur
                            } label: {
                                Text("Edit")
                                    .font(GalleryTheme.body(13, weight: .semibold))
                                    .foregroundStyle(GalleryTheme.ink)
                                    .padding(.horizontal, 12)
                                    .frame(height: 34)
                                    .background(GalleryTheme.surface)
                                    .clipShape(Capsule())
                                    .overlay(Capsule().stroke(GalleryTheme.hairline, lineWidth: 1))
                            }

                            Button {
                                let deletingID = cur.id
                                let nextID = items.first(where: { $0.id != deletingID })?.id
                                onDelete(deletingID)
                                if let nextID {
                                    currentID = nextID
                                } else {
                                    onClose()
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .font(GalleryTheme.body(13, weight: .semibold))
                                    .foregroundStyle(.red)
                                    .frame(width: 34, height: 34)
                                    .background(Color.red.opacity(0.08))
                                    .clipShape(Circle())
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 6)

                    // Smooth full-screen swipe pager
                    TabView(selection: $currentID) {
                        ForEach(items) { item in
                            GeometryReader { g in
                                Group {
                                    if let img = images[item.id] {
                                        Image(uiImage: img)
                                            .resizable()
                                            .scaledToFit()
                                            .scaleEffect(item.id == currentID ? zoomScale : 1.0)
                                            .frame(width: g.size.width, height: g.size.height)
                                            .onTapGesture(count: 2) {
                                                withAnimation(.spring(response: 0.28)) {
                                                    zoomScale = (zoomScale > 1.2) ? 1.0 : 2.0
                                                }
                                            }
                                    } else {
                                        VStack {
                                            Image(systemName: "photo")
                                                .font(.system(size: 40))
                                                .foregroundStyle(GalleryTheme.inkSecondary)
                                        }
                                        .frame(width: g.size.width, height: g.size.height)
                                    }
                                }
                            }
                            .tag(item.id)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    .onChange(of: currentID) { _, _ in
                        zoomScale = 1.0
                    }

                    // Bottom Museum Placard
                    if let cur = currentItem {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(cur.title)
                                    .font(GalleryTheme.title(21, weight: .semibold))
                                    .foregroundStyle(GalleryTheme.ink)
                                    .lineLimit(1)
                                Spacer()
                                Text(unit.formatDimensions(width: cur.widthMeters, height: cur.heightMeters))
                                    .font(GalleryTheme.metric(14, weight: .bold))
                                    .foregroundStyle(GalleryTheme.accent)
                            }

                            if !cur.artist.isEmpty || !cur.artworkDate.isEmpty {
                                let line = [cur.artist, cur.artworkDate].filter { !$0.isEmpty }.joined(separator: ", ")
                                Text(line)
                                    .font(GalleryTheme.body(14, weight: .medium))
                                    .foregroundStyle(GalleryTheme.ink)
                            }

                            HStack {
                                Text("\(cur.roomName) · \(cur.wallLabel)")
                                    .font(GalleryTheme.body(12, weight: .medium))
                                    .foregroundStyle(GalleryTheme.inkSecondary)
                                Spacer()
                                Text("Scanned \(cur.scannedAt.formatted(date: .abbreviated, time: .omitted))")
                                    .font(GalleryTheme.metric(11, weight: .regular))
                                    .foregroundStyle(GalleryTheme.inkSecondary)
                            }

                            if !cur.notes.isEmpty {
                                Text(cur.notes)
                                    .font(GalleryTheme.body(12, weight: .regular))
                                    .foregroundStyle(GalleryTheme.inkSecondary)
                                    .lineLimit(2)
                            }
                        }
                        .padding(16)
                        .background(GalleryTheme.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .overlay(RoundedRectangle(cornerRadius: 18).stroke(GalleryTheme.hairline, lineWidth: 1))
                        .padding(.horizontal, 14)
                        .padding(.bottom, 12)
                    }
                }
            }
        }
        .preferredColorScheme(.light)
        .sheet(item: $editingItem) { item in
            CatalogArtworkEditorSheet(
                initialItem: item,
                initialImage: images[item.id],
                unit: unit,
                onSave: { updated, newImg in
                    onSaveEdit(updated, newImg)
                    editingItem = nil
                },
                onDelete: { id in
                    editingItem = nil
                    let nextID = items.first(where: { $0.id != id })?.id
                    onDelete(id)
                    if let nextID {
                        currentID = nextID
                    } else {
                        onClose()
                    }
                }
            )
        }
    }
}

// MARK: - Edit / Swap Artwork Sheet (Optional Artist, Artwork Date, Notes & Scan Date)

private struct CatalogArtworkEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let unit: ArtMeasurementUnit
    let onSave: (CatalogArtworkItem, UIImage?) -> Void
    let onDelete: (UUID) -> Void

    @State private var item: CatalogArtworkItem
    @State private var previewImage: UIImage?
    @State private var replacedImage: UIImage?
    @State private var widthInchesText: String
    @State private var heightInchesText: String
    @State private var showPhotoPicker = false
    @State private var showCameraPicker = false
    @State private var pickerItem: PhotosPickerItem?

    init(
        initialItem: CatalogArtworkItem,
        initialImage: UIImage?,
        unit: ArtMeasurementUnit,
        onSave: @escaping (CatalogArtworkItem, UIImage?) -> Void,
        onDelete: @escaping (UUID) -> Void
    ) {
        self.unit = unit
        self.onSave = onSave
        self.onDelete = onDelete
        _item = State(initialValue: initialItem)
        _previewImage = State(initialValue: initialImage)
        _widthInchesText = State(initialValue: String(format: "%.1f", initialItem.widthMeters * 39.3701))
        _heightInchesText = State(initialValue: String(format: "%.1f", initialItem.heightMeters * 39.3701))
    }

    var body: some View {
        NavigationStack {
            Form {
                if let img = previewImage {
                    Section {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 220)
                            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                    }
                }

                Section("Swap Photo") {
                    Button {
                        showPhotoPicker = true
                    } label: {
                        Label("Choose Replacement Photo", systemImage: "photo.on.rectangle")
                    }

                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button {
                            showCameraPicker = true
                        } label: {
                            Label("Take New Photo", systemImage: "camera")
                        }
                    }
                }

                Section("Artwork Info") {
                    TextField("Title", text: $item.title)
                    TextField("Artist (optional)", text: $item.artist)
                    TextField("Artwork Date (e.g. 2023, optional)", text: $item.artworkDate)
                    TextField("Notes (optional)", text: $item.notes, axis: .vertical)
                        .lineLimit(2...4)
                }

                Section("Location & Scan Date") {
                    TextField("Room Name", text: $item.roomName)
                    TextField("Wall ID (e.g. Wall A)", text: $item.wallLabel)
                    HStack {
                        Text("Scan Date")
                        Spacer()
                        Text(item.scannedAt.formatted(date: .abbreviated, time: .shortened))
                            .foregroundStyle(GalleryTheme.inkSecondary)
                    }
                }

                Section("Dimensions (Inches)") {
                    HStack {
                        Text("Width (in)")
                        Spacer()
                        TextField("18.0", text: $widthInchesText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                    HStack {
                        Text("Height (in)")
                        Spacer()
                        TextField("24.0", text: $heightInchesText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                }

                Section {
                    Button("Remove from Catalog", role: .destructive) {
                        onDelete(item.id)
                    }
                }
            }
            .navigationTitle("Edit Catalog Work")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        if let wIn = Float(widthInchesText), wIn > 1 {
                            item.widthMeters = wIn * 0.0254
                        }
                        if let hIn = Float(heightInchesText), hIn > 1 {
                            item.heightMeters = hIn * 0.0254
                        }
                        onSave(item, replacedImage)
                    }
                    .fontWeight(.semibold)
                }
            }
            .photosPicker(isPresented: $showPhotoPicker, selection: $pickerItem, matching: .images)
            .onChange(of: pickerItem) { _, newItem in
                guard let newItem else { return }
                Task { @MainActor in
                    if let data = try? await newItem.loadTransferable(type: Data.self),
                       let img = UIImage(data: data) {
                        previewImage = img
                        replacedImage = img
                    }
                    pickerItem = nil
                }
            }
            .fullScreenCover(isPresented: $showCameraPicker) {
                CatalogCameraPicker { img in
                    showCameraPicker = false
                    if let img {
                        previewImage = img
                        replacedImage = img
                    }
                }
            }
        }
    }
}

// MARK: - Tap-to-Mark Walk & Scan Camera (With Pause/Resume & Inline Metadata)

private struct ArtCatalogWalkScanView: View {
    let store: ArtCatalogStore
    let initialRoomName: String
    let existingWalls: [CatalogWallSegment]
    let onFinish: () -> Void

    @StateObject private var manager = ArtCatalogScanManager()
    @State private var showRoomAlert = false
    @State private var roomDraft = "Main Room"
    @State private var editingSessionEntry: CapturedWalkEntry?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                CatalogARViewRepresentable(manager: manager)
                    .ignoresSafeArea()
                    .onAppear {
                        manager.roomName = initialRoomName
                        manager.seedExistingWalls(existingWalls, forRoom: initialRoomName)
                        manager.updateViewportSize(geo.size)
                    }
                    .onChange(of: geo.size) { _, newSize in
                        manager.updateViewportSize(newSize)
                    }

                // Live detected art brackets + Tap-to-Mark overlay
                Canvas { context, size in
                    for box in manager.liveBoxes where box.corners.count == 4 {
                        let pts = box.corners.map { CGPoint(x: CGFloat($0.x) * size.width, y: CGFloat($0.y) * size.height) }
                        var path = Path()
                        path.move(to: pts[0])
                        path.addLine(to: pts[1])
                        path.addLine(to: pts[2])
                        path.addLine(to: pts[3])
                        path.closeSubpath()
                        let color: Color = box.isCaptured ? GalleryTheme.sage : GalleryTheme.accent
                        context.stroke(path, with: .color(color), lineWidth: 2.2)

                        let midTop = CGPoint(x: (pts[0].x + pts[1].x) * 0.5, y: max(56, min(pts[0].y, pts[1].y) - 14))
                        let txt = context.resolve(
                            Text(box.isCaptured ? "✓ \(box.label)" : "\(box.label) · Tap")
                                .font(GalleryTheme.metric(10, weight: .bold))
                                .foregroundColor(.white)
                        )
                        let sz = txt.measure(in: CGSize(width: 260, height: 22))
                        let pill = Path(roundedRect: CGRect(x: midTop.x - (sz.width + 12) * 0.5, y: midTop.y - 10, width: sz.width + 12, height: 20), cornerRadius: 10)
                        context.fill(pill, with: .color(color.opacity(0.92)))
                        context.draw(txt, at: midTop)
                    }
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)

                // Tap anywhere on an artwork to capture & crop it into the catalog
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onEnded { value in
                                let dist = hypot(value.translation.width, value.translation.height)
                                guard dist < 12 else { return }
                                let nx = max(0, min(1, Float(value.location.x / max(1, geo.size.width))))
                                let ny = max(0, min(1, Float(value.location.y / max(1, geo.size.height))))
                                manager.markArtwork(at: SIMD2<Float>(nx, ny))
                            }
                    )

                VStack(spacing: 10) {
                    // Top HUD
                    HStack(spacing: 8) {
                        Button(action: onFinish) {
                            Image(systemName: "xmark")
                                .font(GalleryTheme.body(14, weight: .semibold))
                                .foregroundStyle(GalleryTheme.ink)
                                .frame(width: 36, height: 36)
                                .background(GalleryTheme.hudFill)
                                .clipShape(Circle())
                                .overlay(Circle().stroke(GalleryTheme.hudBorder, lineWidth: 0.9))
                        }

                        Button {
                            roomDraft = manager.roomName
                            showRoomAlert = true
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "tag")
                                Text(manager.roomName)
                                    .lineLimit(1)
                            }
                            .font(GalleryTheme.body(12, weight: .semibold))
                            .foregroundStyle(GalleryTheme.ink)
                            .padding(.horizontal, 10)
                            .frame(height: 36)
                            .background(GalleryTheme.hudFill)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(GalleryTheme.hudBorder, lineWidth: 0.9))
                        }

                        Spacer()

                        // Pause / Resume button (retains walls & captured artworks)
                        Button {
                            if manager.isPaused {
                                manager.resumeScan()
                            } else {
                                manager.pauseScan()
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: manager.isPaused ? "play.fill" : "pause.fill")
                                Text(manager.isPaused ? "Resume" : "Pause")
                            }
                            .font(GalleryTheme.body(12, weight: .semibold))
                            .foregroundStyle(manager.isPaused ? .white : GalleryTheme.ink)
                            .padding(.horizontal, 11)
                            .frame(height: 36)
                            .background(manager.isPaused ? GalleryTheme.accent : GalleryTheme.hudFill)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(manager.isPaused ? GalleryTheme.accent : GalleryTheme.hudBorder, lineWidth: 0.9))
                        }

                        Text("\(manager.wallSegments.count)W · \(manager.capturedEntries.count)")
                            .font(GalleryTheme.metric(12, weight: .bold))
                            .foregroundStyle(GalleryTheme.ink)
                            .padding(.horizontal, 10)
                            .frame(height: 36)
                            .background(GalleryTheme.hudFill)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(GalleryTheme.hudBorder, lineWidth: 0.9))
                    }

                    if let banner = manager.statusBanner {
                        Text(banner)
                            .font(GalleryTheme.body(12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(GalleryTheme.ink.opacity(0.9))
                            .clipShape(Capsule())
                    } else {
                        Text(manager.isPaused
                             ? "Paused · tap Resume anytime to keep walking & mapping walls"
                             : "Tap any artwork on screen to crop & store · \(manager.isLiDARActive ? "LiDAR Active" : "ARKit Mode")")
                            .font(GalleryTheme.body(11, weight: .medium))
                            .foregroundStyle(GalleryTheme.ink)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(GalleryTheme.hudFill)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(GalleryTheme.hudBorder, lineWidth: 0.8))
                    }

                    Spacer()

                    // Live captured strip (tap thumbnail to add Artist/Date/Notes right away)
                    if !manager.capturedEntries.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(manager.capturedEntries) { entry in
                                    ZStack(alignment: .topTrailing) {
                                        Button {
                                            editingSessionEntry = entry
                                        } label: {
                                            VStack(spacing: 3) {
                                                Image(uiImage: entry.image)
                                                    .resizable()
                                                    .scaledToFill()
                                                    .frame(width: 58, height: 58)
                                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                                Text(entry.item.title)
                                                    .font(GalleryTheme.metric(9, weight: .bold))
                                                    .foregroundStyle(GalleryTheme.ink)
                                                    .lineLimit(1)
                                                    .frame(width: 58)
                                            }
                                            .padding(5)
                                            .background(GalleryTheme.hudFill)
                                            .clipShape(RoundedRectangle(cornerRadius: 10))
                                        }
                                        .buttonStyle(.plain)

                                        Button {
                                            manager.removeSessionCapture(entry.id)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.system(size: 16))
                                                .foregroundStyle(.white, Color.red)
                                        }
                                        .offset(x: 4, y: -4)
                                    }
                                }
                            }
                            .padding(.horizontal, 4)
                        }
                    }

                    // Bottom controls
                    HStack(spacing: 10) {
                        Button {
                            manager.captureBestVisibleNow()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "camera.aperture")
                                Text("Mark Best")
                            }
                            .font(GalleryTheme.body(13, weight: .semibold))
                            .foregroundStyle(GalleryTheme.ink)
                            .padding(.horizontal, 14)
                            .frame(height: 48)
                            .background(GalleryTheme.hudFill)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(GalleryTheme.hudBorder, lineWidth: 1))
                        }

                        Button {
                            _ = manager.commitSessionToStore(store)
                            onFinish()
                        } label: {
                            Text(manager.capturedEntries.isEmpty ? "Done" : "Save \(manager.capturedEntries.count) to Catalog")
                                .font(GalleryTheme.body(15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .frame(height: 48)
                                .background(manager.capturedEntries.isEmpty ? GalleryTheme.ink : GalleryTheme.accent)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
        .preferredColorScheme(.light)
        .onAppear { manager.start() }
        .onDisappear { manager.stop() }
        .sheet(item: $editingSessionEntry) { entry in
            CatalogArtworkEditorSheet(
                initialItem: entry.item,
                initialImage: entry.image,
                unit: manager.unit,
                onSave: { updated, _ in
                    manager.updateSessionEntry(updated)
                    editingSessionEntry = nil
                },
                onDelete: { id in
                    manager.removeSessionCapture(id)
                    editingSessionEntry = nil
                }
            )
        }
        .alert("Room / Space Name", isPresented: $showRoomAlert) {
            TextField("e.g. Living Room, North Hall", text: $roomDraft)
            Button("OK") {
                manager.roomName = roomDraft
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

// MARK: - Catalog PDF Export Sheet (1, 2, 4, or 6 Artworks Per Page)

private struct CatalogExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    let items: [CatalogArtworkItem]
    let walls: [CatalogWallSegment]
    let images: [UUID: UIImage]

    @State private var catalogTitle: String
    @State private var perPage: CatalogExportPerPage = .four
    @State private var unit: ArtMeasurementUnit
    @State private var includeWallMap: Bool = true
    @State private var shareURL: CatalogShareURL?

    init(
        items: [CatalogArtworkItem],
        walls: [CatalogWallSegment],
        images: [UUID: UIImage],
        initialTitle: String,
        unit: ArtMeasurementUnit
    ) {
        self.items = items
        self.walls = walls
        self.images = images
        _catalogTitle = State(initialValue: initialTitle)
        _unit = State(initialValue: unit)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Catalog Title") {
                    TextField("Gallery Art Catalog", text: $catalogTitle)
                }

                Section {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        ForEach(CatalogExportPerPage.allCases) { option in
                            let selected = (perPage == option)
                            Button {
                                perPage = option
                            } label: {
                                VStack(spacing: 4) {
                                    Text(option.title)
                                        .font(GalleryTheme.metric(14, weight: .bold))
                                    Text(option.subtitle)
                                        .font(GalleryTheme.body(11, weight: .regular))
                                }
                                .foregroundStyle(selected ? .white : GalleryTheme.ink)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(selected ? GalleryTheme.accent : GalleryTheme.surfaceMuted)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)

                    Picker("Units", selection: $unit) {
                        ForEach(ArtMeasurementUnit.allCases) { u in
                            Text(u.rawValue).tag(u)
                        }
                    }

                    Toggle("Include Mapped Walls (A, B, C...)", isOn: $includeWallMap)
                } header: {
                    Text("Artworks Per Page & Map")
                }

                Section {
                    Button {
                        let pdf = buildPDF()
                        ArtCatalogPDFExporter.presentPrintDialog(pdfData: pdf, jobName: catalogTitle)
                    } label: {
                        Label("Print Exhibition Catalog", systemImage: "printer.fill")
                            .foregroundStyle(GalleryTheme.accent)
                    }

                    Button {
                        let pdf = buildPDF()
                        if let url = ArtCatalogPDFExporter.writeTemporaryPDF(pdf, fileName: catalogTitle) {
                            shareURL = CatalogShareURL(url: url)
                        }
                    } label: {
                        Label("Share / Save PDF", systemImage: "square.and.arrow.up")
                    }
                }
            }
            .navigationTitle("Export Art Catalog")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $shareURL) { item in
                CatalogActivityView(items: [item.url])
            }
        }
    }

    private func buildPDF() -> Data {
        ArtCatalogPDFExporter.generateCatalogPDF(
            items: items,
            walls: walls,
            images: images,
            perPage: perPage,
            unit: unit,
            includeWallMap: includeWallMap,
            catalogTitle: catalogTitle.isEmpty ? "Gallery Art Catalog" : catalogTitle
        )
    }
}

private struct CatalogShareURL: Identifiable {
    let id = UUID()
    let url: URL
}

private struct CatalogActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct CatalogCameraPicker: UIViewControllerRepresentable {
    let onComplete: (UIImage?) -> Void

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let onComplete: (UIImage?) -> Void
        init(onComplete: @escaping (UIImage?) -> Void) { self.onComplete = onComplete }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let img = (info[.editedImage] ?? info[.originalImage]) as? UIImage
            onComplete(img)
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            onComplete(nil)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onComplete: onComplete) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            picker.sourceType = .camera
        }
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}
}

private struct CatalogARViewRepresentable: UIViewRepresentable {
    let manager: ArtCatalogScanManager

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.session = manager.arSession
        view.rendersMotionBlur = false
        return view
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {}
}
