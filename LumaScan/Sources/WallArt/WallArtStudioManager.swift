import ARKit
import Combine
import Foundation
import QuartzCore
import SceneKit
import UIKit
import Vision
import simd

private final class WallArtBridge: @unchecked Sendable {
    let lock = NSLock()
    var isFrozen = false
    var isVisionBusy = false
    var lastAnalyzeTimestamp: TimeInterval = 0
    var countFilter: ArtCountFilter = .auto
    var dismissedCenters: [SIMD3<Float>] = []
    var latestPlanes: [UUID: MeasuredPlaneInput] = [:]
    var latestDepthGrid: [Float] = []
    var latestCameraTransform = matrix_identity_float4x4
    var latestIntrinsics: (fx: Float, fy: Float, cx: Float, cy: Float) = (0.78, 1.04, 0.5, 0.5)
    var trackedArtworks: [DetectedArtwork] = []
    var viewportSize = CGSize(width: 390, height: 844)
}

private struct VisionWorkPacket: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let camera: ARCamera
    let depthGrid: [Float]
    let planes: [MeasuredPlaneInput]
    let intrinsics: (fx: Float, fy: Float, cx: Float, cy: Float)
    let cameraTransform: simd_float4x4
    let timestamp: TimeInterval
    let viewportSize: CGSize
    let countFilter: ArtCountFilter
    let dismissedCenters: [SIMD3<Float>]
}

@MainActor
final class WallArtStudioManager: NSObject, ObservableObject, ARSessionDelegate {
    @Published var unit: ArtMeasurementUnit = .inches
    @Published var showMeasurements: Bool = true
    @Published var labelPlacement: ArtLabelPlacement = .outside
    @Published var countFilter: ArtCountFilter = .auto {
        didSet {
            bridge.lock.lock()
            bridge.countFilter = countFilter
            bridge.lock.unlock()
            applyCountFilterImmediately()
        }
    }
    @Published var isPinMode: Bool = false
    @Published var isFrozen: Bool = false {
        didSet {
            bridge.lock.lock()
            bridge.isFrozen = isFrozen
            bridge.lock.unlock()
        }
    }

    @Published private(set) var artworks: [DetectedArtwork] = [] {
        didSet {
            neighborGaps = WallArtAnalyzer.computeNeighborGaps(artworks: artworks)
        }
    }
    @Published private(set) var neighborGaps: [ArtworkGapMeasurement] = []
    @Published private(set) var groups: [ArtPhotoGroup] = []
    @Published var activeGroupIndex: Int = 0
    @Published var selectedArtworkID: UUID?
    @Published private(set) var dismissedCount: Int = 0
    @Published private(set) var trackingMessage: String = "Point camera at a wall with framed art"
    @Published private(set) var statusBannerMessage: String?
    @Published private(set) var lastCapturedPhoto: UIImage?

    static let maxTrayPhotos = 5
    static let maxActivePlacedArt = 5

    private let groupStore = WallArtGroupStore()

    let isLiDARSupported: Bool = {
        #if !targetEnvironment(simulator)
        return ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
            || ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth)
        #else
        return false
        #endif
    }()

    let arSession = ARSession()
    nonisolated private let bridge = WallArtBridge()
    nonisolated private let visionQueue = DispatchQueue(label: "com.timspinops.lumascan.artvision", qos: .userInitiated)

    private weak var scnView: ARSCNView?
    private let artRootNode = SCNNode()
    private var artNodes: [UUID: SCNNode] = [:]
    private var replacementImages: [UUID: UIImage] = [:]

    nonisolated private let gridWidth = 48
    nonisolated private let gridHeight = 36

    override init() {
        self.groups = groupStore.loadGroups()
        if let firstNonEmpty = self.groups.firstIndex(where: { !$0.photos.isEmpty }) {
            self.activeGroupIndex = firstNonEmpty
        }
        super.init()
        arSession.delegate = self
    }

    var safeActiveGroupIndex: Int {
        min(max(0, activeGroupIndex), max(0, groups.count - 1))
    }

    var activeGroup: ArtPhotoGroup {
        guard !groups.isEmpty else { return ArtPhotoGroup(index: 0, name: "Group 1", photos: []) }
        return groups[safeActiveGroupIndex]
    }

    var trayPhotos: [TrayPhoto] {
        activeGroup.photos
    }

    var hasAnySavedPhotos: Bool {
        groups.contains { !$0.photos.isEmpty }
    }

    var selectedArtwork: DetectedArtwork? {
        guard let id = selectedArtworkID else { return nil }
        return artworks.first { $0.id == id }
    }

    var activeSwappedOrPinnedCount: Int {
        artworks.filter { $0.hasReplacementArt || $0.isPinnedByUser }.count
    }

    func attachSceneView(_ view: ARSCNView) {
        self.scnView = view
        if artRootNode.parent == nil {
            view.scene.rootNode.addChildNode(artRootNode)
        }
        for art in artworks where art.hasReplacementArt {
            if let img = replacementImages[art.id] {
                rebuildArtNode(for: art, image: img)
            }
        }
    }

    func updateViewportSize(_ size: CGSize) {
        guard size.width > 10, size.height > 10 else { return }
        bridge.lock.lock()
        bridge.viewportSize = size
        bridge.lock.unlock()
    }

    func start() {
        UIApplication.shared.isIdleTimerDisabled = true
        #if !targetEnvironment(simulator)
        guard ARWorldTrackingConfiguration.isSupported else {
            trackingMessage = "Wall Art AR requires an iPhone with ARKit"
            return
        }
        let config = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            config.frameSemantics.insert(.smoothedSceneDepth)
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        config.planeDetection = [.vertical]
        config.environmentTexturing = .automatic
        arSession.run(config, options: [.resetTracking, .removeExistingAnchors])
        #else
        trackingMessage = "Preview Mode — drag photos onto frames or tap Pin"
        seedSimulatorPreview()
        #endif
    }

    func stop() {
        UIApplication.shared.isIdleTimerDisabled = false
        arSession.pause()
    }

    // MARK: - 3 Saved Photo Groups & Active Tray

    func addPhotosToActiveGroup(_ images: [UIImage], autoApply: Bool = true) {
        guard !images.isEmpty, !groups.isEmpty else { return }
        let idx = safeActiveGroupIndex
        var added = 0
        for img in images {
            guard groups[idx].photos.count < Self.maxTrayPhotos else { break }
            groups[idx].photos.append(TrayPhoto(id: UUID(), image: img))
            added += 1
        }
        groupStore.saveGroups(groups)

        if autoApply && added > 0 {
            applyActiveGroupToWall()
        } else if added == 0 && groups[idx].photos.count >= Self.maxTrayPhotos {
            showTransientBanner("\(groups[idx].name) holds up to 5 photos")
        } else if images.count > added {
            showTransientBanner("Added \(added) photos (5 max per group)")
        }
    }

    func selectGroup(_ index: Int) {
        guard (0..<groups.count).contains(index) else { return }
        activeGroupIndex = index
        if !groups[index].photos.isEmpty {
            applyActiveGroupToWall()
            showTransientBanner("Showing \(groups[index].name)")
        }
    }

    func applyActiveGroupToWall() {
        let photos = activeGroup.photos
        guard !photos.isEmpty else { return }

        if artworks.isEmpty {
            createPinnedArtwork(at: SIMD2<Float>(0.5, 0.45), trayPhotoID: photos[0].id)
            return
        }

        relabelArtworksLeftToRight()
        let countLimit = min(photos.count, Self.maxActivePlacedArt)
        for i in 0..<artworks.count {
            let artID = artworks[i].id
            if i < countLimit {
                let photo = photos[i]
                replacementImages[artID] = photo.image
                artworks[i].assignedTrayPhotoID = photo.id
                artworks[i].hasReplacementArt = true
                artworks[i].isLocked = true
                rebuildArtNode(for: artworks[i], image: photo.image)
            } else if artworks[i].hasReplacementArt {
                replacementImages.removeValue(forKey: artID)
                artNodes[artID]?.removeFromParentNode()
                artNodes.removeValue(forKey: artID)
                artworks[i].hasReplacementArt = false
                artworks[i].assignedTrayPhotoID = nil
                if !artworks[i].isPinnedByUser {
                    artworks[i].isLocked = false
                }
            }
        }
        if selectedArtworkID == nil {
            selectedArtworkID = artworks.first?.id
        }
        syncBridgeArtworks()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    func removeTrayPhoto(_ photoID: UUID) {
        guard !groups.isEmpty else { return }
        let gIdx = safeActiveGroupIndex
        groups[gIdx].photos.removeAll { $0.id == photoID }
        groupStore.saveGroups(groups)

        for i in 0..<artworks.count where artworks[i].assignedTrayPhotoID == photoID {
            let artID = artworks[i].id
            replacementImages.removeValue(forKey: artID)
            artNodes[artID]?.removeFromParentNode()
            artNodes.removeValue(forKey: artID)
            artworks[i].hasReplacementArt = false
            artworks[i].assignedTrayPhotoID = nil
            if !artworks[i].isPinnedByUser {
                artworks[i].isLocked = false
            }
        }
        syncBridgeArtworks()
    }

    func renameGroup(_ index: Int, to newName: String) {
        guard (0..<groups.count).contains(index) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        groups[index].name = trimmed.isEmpty ? "Group \(index + 1)" : trimmed
        groupStore.saveGroups(groups)
    }

    func clearGroup(_ index: Int) {
        guard (0..<groups.count).contains(index) else { return }
        groups[index].photos.removeAll()
        groupStore.saveGroups(groups)
        if index == safeActiveGroupIndex {
            clearAllReplacements()
        }
    }

    // MARK: - Selection, Hit Testing & Drag-to-Swap / Pinning

    func artworkID(at normalizedPoint: SIMD2<Float>) -> UUID? {
        if let hit = artworks.first(where: { WallArtAnalyzer.pointInQuad(normalizedPoint, quad: $0.screenCorners) }) {
            return hit.id
        }
        var bestID: UUID?
        var bestDist: Float = 0.11
        for art in artworks where !art.screenCorners.isEmpty {
            let cx = art.screenCorners.map(\.x).reduce(0, +) / Float(art.screenCorners.count)
            let cy = art.screenCorners.map(\.y).reduce(0, +) / Float(art.screenCorners.count)
            let d = hypotf(cx - normalizedPoint.x, cy - normalizedPoint.y)
            if d < bestDist {
                bestDist = d
                bestID = art.id
            }
        }
        return bestID
    }

    func selectArtwork(at normalizedPoint: SIMD2<Float>) {
        if let hitID = artworkID(at: normalizedPoint) {
            selectedArtworkID = hitID
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            return
        }
        if isPinMode {
            pinEmptySpot(at: normalizedPoint)
        } else {
            selectedArtworkID = nil
        }
    }

    func assignTrayPhoto(_ photoID: UUID, toArtwork artworkID: UUID) {
        guard let photo = trayPhotos.first(where: { $0.id == photoID }),
              let idx = artworks.firstIndex(where: { $0.id == artworkID }) else { return }

        let alreadyCounted = artworks[idx].hasReplacementArt || artworks[idx].isPinnedByUser
        if !alreadyCounted && activeSwappedOrPinnedCount >= Self.maxActivePlacedArt {
            showTransientBanner("Up to 5 swapped or pinned artworks at once")
            return
        }

        replacementImages[artworkID] = photo.image
        artworks[idx].assignedTrayPhotoID = photoID
        artworks[idx].hasReplacementArt = true
        artworks[idx].isLocked = true
        selectedArtworkID = artworkID
        syncBridgeArtworks()
        rebuildArtNode(for: artworks[idx], image: photo.image)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    func dropTrayPhoto(_ photoID: UUID, at normalizedPoint: SIMD2<Float>) {
        if let targetID = artworkID(at: normalizedPoint) {
            assignTrayPhoto(photoID, toArtwork: targetID)
        } else {
            createPinnedArtwork(at: normalizedPoint, trayPhotoID: photoID)
        }
    }

    func pinEmptySpot(at normalizedPoint: SIMD2<Float>) {
        createPinnedArtwork(at: normalizedPoint, trayPhotoID: nil)
    }

    private func createPinnedArtwork(at normalizedPoint: SIMD2<Float>, trayPhotoID: UUID?) {
        guard activeSwappedOrPinnedCount < Self.maxActivePlacedArt else {
            showTransientBanner("Up to 5 swapped or pinned artworks at once")
            return
        }

        let photo = trayPhotoID.flatMap { id in trayPhotos.first(where: { $0.id == id }) }
        let hit = wallHit(at: normalizedPoint)
        let preset: StandardCanvasSize = .size16x20
        let dim: SIMD2<Float>
        if let img = photo?.image,
           let matched = preset.dimensionsMeters(matchingAspectOf: Float(img.size.width), height: Float(img.size.height)) {
            dim = matched
        } else {
            dim = SIMD2<Float>(0.3556, 0.4572) // 14 x 18 in default pinned spot
        }

        let worldCorners = recomputeWorldCorners(
            around: hit.point,
            normal: hit.normal,
            width: dim.x,
            height: dim.y
        )
        let screenCorners = projectWorldCorners(worldCorners, fallbackCenterNorm: normalizedPoint, width: dim.x, height: dim.y)

        bridge.lock.lock()
        let camT = bridge.latestCameraTransform
        bridge.lock.unlock()
        let camPos = SIMD3<Float>(camT.columns.3.x, camT.columns.3.y, camT.columns.3.z)

        let newID = UUID()
        let newArt = DetectedArtwork(
            id: newID,
            indexLabel: "ART \(artworks.count + 1)",
            worldCenter: hit.point,
            worldNormal: hit.normal,
            worldCorners: worldCorners,
            screenCorners: screenCorners,
            widthMeters: dim.x,
            heightMeters: dim.y,
            areaSqMeters: dim.x * dim.y,
            distanceMeters: max(0.3, simd_length(hit.point - camPos)),
            confidence: 1.0,
            lastSeenTimestamp: CACurrentMediaTime(),
            isLocked: true,
            hasReplacementArt: photo != nil,
            isPinnedByUser: true,
            assignedTrayPhotoID: photo?.id,
            frameStyle: .galleryBlack,
            sizePreset: photo != nil ? preset : .matchDetected,
            scaleMultiplier: 1.0
        )

        artworks.append(newArt)
        relabelArtworksLeftToRight()
        selectedArtworkID = newID
        if let img = photo?.image {
            replacementImages[newID] = img
            rebuildArtNode(for: newArt, image: img)
        } else {
            showTransientBanner("Spot pinned — drag or tap a photo to place")
        }
        syncBridgeArtworks()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    func handleArtworkDragDrop(sourceID: UUID, to normalizedPoint: SIMD2<Float>) {
        guard let srcIdx = artworks.firstIndex(where: { $0.id == sourceID }) else { return }

        if let dstID = artworkID(at: normalizedPoint), dstID != sourceID,
           let dstIdx = artworks.firstIndex(where: { $0.id == dstID }) {
            let srcImg = replacementImages[sourceID]
            let dstImg = replacementImages[dstID]
            let srcPhotoID = artworks[srcIdx].assignedTrayPhotoID
            let dstPhotoID = artworks[dstIdx].assignedTrayPhotoID

            if srcImg == nil && dstImg == nil {
                selectedArtworkID = dstID
                return
            }

            if let sImg = srcImg, let dImg = dstImg {
                // Swap photos between two artworks
                replacementImages[sourceID] = dImg
                replacementImages[dstID] = sImg
                artworks[srcIdx].assignedTrayPhotoID = dstPhotoID
                artworks[dstIdx].assignedTrayPhotoID = srcPhotoID
                rebuildArtNode(for: artworks[srcIdx], image: dImg)
                rebuildArtNode(for: artworks[dstIdx], image: sImg)
            } else if let sImg = srcImg {
                // Move photo from source onto destination artwork
                let dstAlreadyCounted = artworks[dstIdx].hasReplacementArt || artworks[dstIdx].isPinnedByUser
                if !dstAlreadyCounted && artworks[srcIdx].isPinnedByUser && activeSwappedOrPinnedCount >= Self.maxActivePlacedArt {
                    showTransientBanner("Up to 5 swapped or pinned artworks at once")
                    return
                }
                replacementImages[dstID] = sImg
                artworks[dstIdx].assignedTrayPhotoID = srcPhotoID
                artworks[dstIdx].hasReplacementArt = true
                artworks[dstIdx].isLocked = true
                rebuildArtNode(for: artworks[dstIdx], image: sImg)

                replacementImages.removeValue(forKey: sourceID)
                artNodes[sourceID]?.removeFromParentNode()
                artNodes.removeValue(forKey: sourceID)
                artworks[srcIdx].hasReplacementArt = false
                artworks[srcIdx].assignedTrayPhotoID = nil
                if !artworks[srcIdx].isPinnedByUser {
                    artworks[srcIdx].isLocked = false
                }
            }
            selectedArtworkID = dstID
            syncBridgeArtworks()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            return
        }

        // Dropped onto open wall space -> reposition artwork to new spot on wall
        let hit = wallHit(at: normalizedPoint)
        let w = artworks[srcIdx].displayWidthMeters
        let h = artworks[srcIdx].displayHeightMeters
        let worldCorners = recomputeWorldCorners(around: hit.point, normal: hit.normal, width: w, height: h)
        let screenCorners = projectWorldCorners(worldCorners, fallbackCenterNorm: normalizedPoint, width: w, height: h)

        artworks[srcIdx].worldCenter = hit.point
        artworks[srcIdx].worldNormal = hit.normal
        artworks[srcIdx].worldCorners = worldCorners
        artworks[srcIdx].screenCorners = screenCorners
        artworks[srcIdx].isLocked = true
        artworks[srcIdx].isPinnedByUser = true
        relabelArtworksLeftToRight()
        syncBridgeArtworks()

        if let img = replacementImages[sourceID] {
            rebuildArtNode(for: artworks[srcIdx], image: img)
        }
        selectedArtworkID = sourceID
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func applyReplacementPhoto(_ image: UIImage, to artworkID: UUID) {
        guard let idx = artworks.firstIndex(where: { $0.id == artworkID }) else { return }
        let alreadyCounted = artworks[idx].hasReplacementArt || artworks[idx].isPinnedByUser
        if !alreadyCounted && activeSwappedOrPinnedCount >= Self.maxActivePlacedArt {
            showTransientBanner("Up to 5 swapped or pinned artworks at once")
            return
        }
        replacementImages[artworkID] = image
        artworks[idx].hasReplacementArt = true
        artworks[idx].isLocked = true
        syncBridgeArtworks()
        rebuildArtNode(for: artworks[idx], image: image)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    func updateSelectedStyle(_ style: ArtFrameStyle) {
        guard let id = selectedArtworkID,
              let idx = artworks.firstIndex(where: { $0.id == id }) else { return }
        artworks[idx].frameStyle = style
        syncBridgeArtworks()
        if let img = replacementImages[id] {
            rebuildArtNode(for: artworks[idx], image: img)
        }
    }

    func updateSelectedSizePreset(_ preset: StandardCanvasSize) {
        guard let id = selectedArtworkID,
              let idx = artworks.firstIndex(where: { $0.id == id }) else { return }
        artworks[idx].sizePreset = preset
        refreshBoundsForSelected(at: idx)
    }

    func updateSelectedScale(_ scale: Float) {
        guard let id = selectedArtworkID,
              let idx = artworks.firstIndex(where: { $0.id == id }) else { return }
        artworks[idx].scaleMultiplier = max(0.5, min(1.5, scale))
        refreshBoundsForSelected(at: idx)
    }

    func toggleLockSelected() {
        guard let id = selectedArtworkID,
              let idx = artworks.firstIndex(where: { $0.id == id }) else { return }
        artworks[idx].isLocked.toggle()
        syncBridgeArtworks()
    }

    func removeReplacementArt(for id: UUID) {
        guard let idx = artworks.firstIndex(where: { $0.id == id }) else { return }
        replacementImages.removeValue(forKey: id)
        artNodes[id]?.removeFromParentNode()
        artNodes.removeValue(forKey: id)

        if artworks[idx].isPinnedByUser && !artworks[idx].hasReplacementArt {
            // Unpin empty pin
            artworks.remove(at: idx)
            relabelArtworksLeftToRight()
            selectedArtworkID = artworks.first?.id
        } else if artworks[idx].isPinnedByUser {
            // Keep pin, remove only the photo
            artworks[idx].hasReplacementArt = false
            artworks[idx].assignedTrayPhotoID = nil
            artworks[idx].scaleMultiplier = 1.0
            artworks[idx].sizePreset = .matchDetected
        } else {
            artworks[idx].hasReplacementArt = false
            artworks[idx].assignedTrayPhotoID = nil
            artworks[idx].isLocked = false
            artworks[idx].scaleMultiplier = 1.0
            artworks[idx].sizePreset = .matchDetected
        }
        syncBridgeArtworks()
    }

    func dismissArtwork(_ id: UUID) {
        guard let idx = artworks.firstIndex(where: { $0.id == id }) else { return }
        let center = artworks[idx].worldCenter
        let wasPinnedOnly = artworks[idx].isPinnedByUser

        replacementImages.removeValue(forKey: id)
        artNodes[id]?.removeFromParentNode()
        artNodes.removeValue(forKey: id)
        artworks.remove(at: idx)

        if !wasPinnedOnly {
            bridge.lock.lock()
            bridge.dismissedCenters.append(center)
            let count = bridge.dismissedCenters.count
            bridge.lock.unlock()
            dismissedCount = count
        }

        relabelArtworksLeftToRight()
        selectedArtworkID = artworks.first?.id
        syncBridgeArtworks()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func resetDismissed() {
        bridge.lock.lock()
        bridge.dismissedCenters.removeAll()
        bridge.lock.unlock()
        dismissedCount = 0
        showTransientBanner("Ignored areas reset")
    }

    func clearAllReplacements() {
        artworks.removeAll { $0.isPinnedByUser }
        for i in 0..<artworks.count {
            artworks[i].hasReplacementArt = false
            artworks[i].assignedTrayPhotoID = nil
            artworks[i].isLocked = false
            artworks[i].scaleMultiplier = 1.0
            artworks[i].sizePreset = .matchDetected
        }
        replacementImages.removeAll()
        for (_, node) in artNodes {
            node.removeFromParentNode()
        }
        artNodes.removeAll()
        relabelArtworksLeftToRight()
        syncBridgeArtworks()
    }

    func replacementImage(for id: UUID) -> UIImage? {
        replacementImages[id]
    }

    func wallSizeSummaryText() -> String {
        guard !artworks.isEmpty else { return "No artworks detected on wall." }
        var lines = ["Wallwright Wall Art Measurements"]
        for art in artworks {
            let dim = unit.formatDimensions(width: art.displayWidthMeters, height: art.displayHeightMeters)
            let tag = art.hasReplacementArt ? " (Virtual Photo)" : (art.isPinnedByUser ? " (Pinned)" : "")
            lines.append("• \(art.indexLabel): \(dim)\(tag)")
        }
        if !neighborGaps.isEmpty {
            let gapStrs = neighborGaps.map { unit.formatLength($0.gapMeters) }
            lines.append("Spacing between pieces: \(gapStrs.joined(separator: ", "))")
        }
        return lines.joined(separator: "\n")
    }

    func saveWallSnapshot() {
        guard let rendered = captureCompositeWallPhoto() else { return }
        UIImageWriteToSavedPhotosAlbum(rendered, nil, nil, nil)
        lastCapturedPhoto = rendered
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        showTransientBanner("Photo saved", durationSeconds: 3.8)
    }

    func captureSnapshotImage() -> UIImage? {
        captureCompositeWallPhoto()
    }

    private func captureCompositeWallPhoto() -> UIImage? {
        guard let base = scnView?.snapshot() else { return nil }
        guard showMeasurements && !artworks.isEmpty else { return base }

        let size = base.size
        guard size.width > 10, size.height > 10 else { return base }

        let u = unit
        let placement = labelPlacement
        let currentArtworks = artworks
        let currentGaps = neighborGaps

        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            base.draw(in: CGRect(origin: .zero, size: size))
            let cg = ctx.cgContext

            let badgeFill = UIColor(red: 0.975, green: 0.968, blue: 0.952, alpha: 0.94)
            let badgeStroke = UIColor(red: 0.78, green: 0.75, blue: 0.70, alpha: 1.0)
            let inkColor = UIColor(red: 0.090, green: 0.086, blue: 0.078, alpha: 1.0)
            let sageColor = UIColor(red: 0.180, green: 0.435, blue: 0.369, alpha: 1.0)
            let terracottaColor = UIColor(red: 0.722, green: 0.365, blue: 0.231, alpha: 1.0)

            for art in currentArtworks where art.screenCorners.count == 4 {
                let pts = art.screenCorners.map {
                    CGPoint(x: CGFloat($0.x) * size.width, y: CGFloat($0.y) * size.height)
                }

                // Draw crisp corner brackets
                let strokeColor = art.hasReplacementArt ? sageColor : UIColor.white
                cg.setStrokeColor(strokeColor.cgColor)
                cg.setLineWidth(2.4)
                for i in 0..<4 {
                    let cur = pts[i]
                    let prev = pts[(i + 3) % 4]
                    let next = pts[(i + 1) % 4]
                    let v1 = CGPoint(x: cur.x + (prev.x - cur.x) * 0.16, y: cur.y + (prev.y - cur.y) * 0.16)
                    let v2 = CGPoint(x: cur.x + (next.x - cur.x) * 0.16, y: cur.y + (next.y - cur.y) * 0.16)
                    cg.move(to: v1)
                    cg.addLine(to: cur)
                    cg.addLine(to: v2)
                    cg.strokePath()
                }

                // Dimension pill (outside above frame when swapped & Outside Art selected)
                let minX = pts.map(\.x).min() ?? 0
                let maxX = pts.map(\.x).max() ?? 0
                let minY = pts.map(\.y).min() ?? 0
                let maxY = pts.map(\.y).max() ?? 0
                let midX = 0.5 * (minX + maxX)
                let midY = 0.5 * (minY + maxY)

                let badgeCenter: CGPoint
                if art.hasReplacementArt && placement == .outside {
                    let rawY = (minY > 90) ? (minY - 24) : (maxY + 24)
                    badgeCenter = CGPoint(
                        x: max(76, min(size.width - 76, midX)),
                        y: max(44, min(size.height - 44, rawY))
                    )
                } else {
                    badgeCenter = CGPoint(
                        x: max(76, min(size.width - 76, midX)),
                        y: max(44, min(size.height - 44, midY))
                    )
                }

                let dimText = u.formatDimensions(width: art.displayWidthMeters, height: art.displayHeightMeters)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold),
                    .foregroundColor: inkColor
                ]
                let textSize = (dimText as NSString).size(withAttributes: attrs)
                let w = max(textSize.width + 20, 96)
                let h: CGFloat = 28
                let pillRect = CGRect(x: badgeCenter.x - w * 0.5, y: badgeCenter.y - h * 0.5, width: w, height: h)
                let pillPath = UIBezierPath(roundedRect: pillRect, cornerRadius: 9)
                badgeFill.setFill()
                pillPath.fill()
                (art.hasReplacementArt ? terracottaColor : badgeStroke).setStroke()
                pillPath.lineWidth = 1.1
                pillPath.stroke()

                let textOrigin = CGPoint(
                    x: badgeCenter.x - textSize.width * 0.5,
                    y: badgeCenter.y - textSize.height * 0.5
                )
                (dimText as NSString).draw(at: textOrigin, withAttributes: attrs)
            }

            // Draw neighbor gaps
            for gap in currentGaps {
                let p1 = CGPoint(x: CGFloat(gap.startScreen.x) * size.width, y: CGFloat(gap.startScreen.y) * size.height)
                let p2 = CGPoint(x: CGFloat(gap.endScreen.x) * size.width, y: CGFloat(gap.endScreen.y) * size.height)
                cg.setStrokeColor(UIColor.white.withAlphaComponent(0.85).cgColor)
                cg.setLineWidth(1.4)
                cg.setLineDash(phase: 0, lengths: [4, 3])
                cg.move(to: p1)
                cg.addLine(to: p2)
                cg.strokePath()
                cg.setLineDash(phase: 0, lengths: [])

                let mid = CGPoint(x: CGFloat(gap.midScreen.x) * size.width, y: CGFloat(gap.midScreen.y) * size.height)
                let gText = u.formatLength(gap.gapMeters)
                let gAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: inkColor
                ]
                let gSize = (gText as NSString).size(withAttributes: gAttrs)
                let gRect = CGRect(x: mid.x - (gSize.width + 12) * 0.5, y: mid.y - 10, width: gSize.width + 12, height: 20)
                let gPath = UIBezierPath(roundedRect: gRect, cornerRadius: 10)
                badgeFill.setFill()
                gPath.fill()
                badgeStroke.setStroke()
                gPath.lineWidth = 0.8
                gPath.stroke()
                (gText as NSString).draw(
                    at: CGPoint(x: mid.x - gSize.width * 0.5, y: mid.y - gSize.height * 0.5),
                    withAttributes: gAttrs
                )
            }
        }
    }

    private func showTransientBanner(_ message: String, durationSeconds: Double = 2.2) {
        statusBannerMessage = message
        Task { @MainActor [weak self] in
            let nanos = UInt64(durationSeconds * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            if self?.statusBannerMessage == message {
                self?.statusBannerMessage = nil
                if message == "Photo saved" {
                    self?.lastCapturedPhoto = nil
                }
            }
        }
    }

    // MARK: - Geometry Helpers

    private func refreshBoundsForSelected(at idx: Int) {
        let art = artworks[idx]
        let corners = recomputeWorldCorners(
            around: art.worldCenter,
            normal: art.worldNormal,
            width: art.displayWidthMeters,
            height: art.displayHeightMeters
        )
        let centerNorm: SIMD2<Float>
        if !art.screenCorners.isEmpty {
            centerNorm = art.screenCorners.reduce(.zero, +) / Float(art.screenCorners.count)
        } else {
            centerNorm = SIMD2<Float>(0.5, 0.45)
        }
        artworks[idx].worldCorners = corners
        artworks[idx].screenCorners = projectWorldCorners(
            corners,
            fallbackCenterNorm: centerNorm,
            width: art.displayWidthMeters,
            height: art.displayHeightMeters
        )
        syncBridgeArtworks()
        if let img = replacementImages[art.id] {
            rebuildArtNode(for: artworks[idx], image: img)
        }
    }

    private func applyCountFilterImmediately() {
        guard let cap = (countFilter == .auto ? nil : Optional(countFilter.rawValue)), cap >= 1 else { return }
        let preserved = artworks.filter { $0.isLocked || $0.hasReplacementArt || $0.isPinnedByUser }
        let autoDetected = artworks
            .filter { !$0.isLocked && !$0.hasReplacementArt && !$0.isPinnedByUser }
            .sorted { $0.areaSqMeters > $1.areaSqMeters }
        let remainingSlots = max(0, cap - preserved.count)
        let kept = preserved + Array(autoDetected.prefix(remainingSlots))
        artworks = kept
        relabelArtworksLeftToRight()
        if let sel = selectedArtworkID, !artworks.contains(where: { $0.id == sel }) {
            selectedArtworkID = artworks.first?.id
        }
        syncBridgeArtworks()
    }

    private func relabelArtworksLeftToRight() {
        artworks.sort { lhs, rhs in
            let lx = lhs.screenCorners.isEmpty ? lhs.worldCenter.x : (lhs.screenCorners.map(\.x).reduce(0, +) / Float(lhs.screenCorners.count))
            let rx = rhs.screenCorners.isEmpty ? rhs.worldCenter.x : (rhs.screenCorners.map(\.x).reduce(0, +) / Float(rhs.screenCorners.count))
            return lx < rx
        }
        for i in 0..<artworks.count {
            artworks[i].indexLabel = "ART \(i + 1)"
        }
    }

    private func wallHit(at normalizedPoint: SIMD2<Float>) -> (point: SIMD3<Float>, normal: SIMD3<Float>) {
        bridge.lock.lock()
        let camT = bridge.latestCameraTransform
        let intr = bridge.latestIntrinsics
        let depths = bridge.latestDepthGrid
        let planes = Array(bridge.latestPlanes.values)
        bridge.lock.unlock()

        let minX = max(0.02, normalizedPoint.x - 0.10)
        let maxX = min(0.98, normalizedPoint.x + 0.10)
        let minY = max(0.02, normalizedPoint.y - 0.10)
        let maxY = min(0.98, normalizedPoint.y + 0.10)
        let box = [
            SIMD2<Float>(minX, minY),
            SIMD2<Float>(maxX, minY),
            SIMD2<Float>(maxX, maxY),
            SIMD2<Float>(minX, maxY)
        ]

        if let fitted = WallArtAnalyzer.fitWallPlane(
            depths: depths,
            width: gridWidth,
            height: gridHeight,
            rectCornersNorm: box,
            planes: planes,
            fxNorm: intr.fx,
            fyNorm: intr.fy,
            cxNorm: intr.cx,
            cyNorm: intr.cy,
            cameraTransform: camT
        ) {
            return fitted
        }

        let camPos = SIMD3<Float>(camT.columns.3.x, camT.columns.3.y, camT.columns.3.z)
        let ray = WallArtAnalyzer.rayDirectionPortraitNormalized(
            nx: normalizedPoint.x,
            ny: normalizedPoint.y,
            fxNorm: intr.fx,
            fyNorm: intr.fy,
            cxNorm: intr.cx,
            cyNorm: intr.cy,
            cameraTransform: camT
        )

        for p in planes where abs(p.normal.y) < 0.45 {
            if let t = WallArtAnalyzer.intersectRayWithPlane(
                rayOrigin: camPos,
                rayDir: ray,
                planePoint: p.center,
                planeNormal: p.normal
            ) {
                var n = simd_normalize(p.normal)
                if simd_dot(n, -ray) < 0 { n = -n }
                return (camPos + ray * t, n)
            }
        }

        return (camPos + ray * 1.65, -ray)
    }

    private func recomputeWorldCorners(
        around centerWorld: SIMD3<Float>,
        normal wallNormal: SIMD3<Float>,
        width: Float,
        height: Float
    ) -> [SIMD3<Float>] {
        let normal = simd_normalize(wallNormal)
        let worldUp = SIMD3<Float>(0, 1, 0)
        var right = simd_cross(worldUp, normal)
        if simd_length_squared(right) < 1e-6 {
            right = SIMD3<Float>(1, 0, 0)
        } else {
            right = simd_normalize(right)
        }
        let up = simd_normalize(simd_cross(normal, right))
        let hw = width * 0.5
        let hh = height * 0.5
        return [
            centerWorld - right * hw + up * hh,
            centerWorld + right * hw + up * hh,
            centerWorld + right * hw - up * hh,
            centerWorld - right * hw - up * hh
        ]
    }

    private func projectWorldCorners(
        _ cornersWorld: [SIMD3<Float>],
        fallbackCenterNorm: SIMD2<Float>,
        width: Float,
        height: Float
    ) -> [SIMD2<Float>] {
        if isLiDARSupported {
            return cornersWorld.map { projectToNormalized($0) }
        }
        let hwNorm = max(0.06, min(0.24, width * 0.42))
        let hhNorm = max(0.06, min(0.26, height * 0.36))
        let cx = max(hwNorm + 0.04, min(0.96 - hwNorm, fallbackCenterNorm.x))
        let cy = max(hhNorm + 0.10, min(0.84 - hhNorm, fallbackCenterNorm.y))
        return [
            SIMD2<Float>(cx - hwNorm, cy - hhNorm),
            SIMD2<Float>(cx + hwNorm, cy - hhNorm),
            SIMD2<Float>(cx + hwNorm, cy + hhNorm),
            SIMD2<Float>(cx - hwNorm, cy + hhNorm)
        ]
    }

    private func syncBridgeArtworks() {
        let copy = artworks
        bridge.lock.lock()
        bridge.trackedArtworks = copy
        bridge.lock.unlock()
    }

    private func projectToNormalized(_ worldPos: SIMD3<Float>) -> SIMD2<Float> {
        guard let frame = arSession.currentFrame else {
            return SIMD2<Float>(0.5, 0.5)
        }
        bridge.lock.lock()
        let vpSize = bridge.viewportSize
        bridge.lock.unlock()
        let pt = frame.camera.projectPoint(worldPos, orientation: .portrait, viewportSize: vpSize)
        return SIMD2<Float>(
            Float(pt.x / max(1, vpSize.width)),
            Float(pt.y / max(1, vpSize.height))
        )
    }

    // MARK: - SceneKit Virtual Replacement Art Node Builder

    private func rebuildArtNode(for artwork: DetectedArtwork, image: UIImage) {
        artNodes[artwork.id]?.removeFromParentNode()

        let w = CGFloat(max(Float(0.06), artwork.displayWidthMeters))
        let h = CGFloat(max(Float(0.06), artwork.displayHeightMeters))
        let normal = simd_normalize(artwork.worldNormal)
        let worldUp = SIMD3<Float>(0, 1, 0)
        var right = simd_cross(worldUp, normal)
        if simd_length_squared(right) < 1e-6 {
            right = SIMD3<Float>(1, 0, 0)
        } else {
            right = simd_normalize(right)
        }
        let up = simd_normalize(simd_cross(normal, right))

        let container = SCNNode()
        var xform = matrix_identity_float4x4
        xform.columns.0 = SIMD4<Float>(right.x, right.y, right.z, 0)
        xform.columns.1 = SIMD4<Float>(up.x, up.y, up.z, 0)
        xform.columns.2 = SIMD4<Float>(normal.x, normal.y, normal.z, 0)
        let pos = artwork.worldCenter + normal * 0.005
        xform.columns.3 = SIMD4<Float>(pos.x, pos.y, pos.z, 1)
        container.simdTransform = xform

        switch artwork.frameStyle {
        case .frameless:
            let cropped = cropImage(image, toAspectRatio: w / h)
            let box = SCNBox(width: w, height: h, length: 0.022, chamferRadius: 0.001)
            let frontMat = SCNMaterial()
            frontMat.diffuse.contents = cropped
            frontMat.roughness.contents = 0.78
            let edgeMat = SCNMaterial()
            edgeMat.diffuse.contents = UIColor(white: 0.14, alpha: 1.0)
            edgeMat.roughness.contents = 0.85
            box.materials = [frontMat, edgeMat, edgeMat, edgeMat, edgeMat, edgeMat]
            let boxNode = SCNNode(geometry: box)
            boxNode.simdPosition = SIMD3<Float>(0, 0, 0.011)
            container.addChildNode(boxNode)

        case .galleryBlack, .warmOak:
            let cropped = cropImage(image, toAspectRatio: w / h)
            let plane = SCNPlane(width: w, height: h)
            let artMat = SCNMaterial()
            artMat.diffuse.contents = cropped
            artMat.roughness.contents = 0.65
            plane.materials = [artMat]
            let artNode = SCNNode(geometry: plane)
            artNode.simdPosition = SIMD3<Float>(0, 0, 0.012)
            container.addChildNode(artNode)

            let frameColor: UIColor = (artwork.frameStyle == .galleryBlack)
                ? UIColor(white: 0.08, alpha: 1.0)
                : UIColor(red: 0.56, green: 0.39, blue: 0.22, alpha: 1.0)
            let frameThickness = max(CGFloat(0.018), min(w, h) * CGFloat(0.048))
            addFrameBars(to: container, width: w, height: h, thickness: frameThickness, depth: CGFloat(0.028), color: frameColor)

        case .museumMat:
            let innerW = w * CGFloat(0.74)
            let innerH = h * CGFloat(0.74)
            let cropped = cropImage(image, toAspectRatio: innerW / innerH)

            let matPlane = SCNPlane(width: w, height: h)
            let matMat = SCNMaterial()
            matMat.diffuse.contents = UIColor(red: 0.96, green: 0.95, blue: 0.92, alpha: 1.0)
            matMat.roughness.contents = 0.85
            matPlane.materials = [matMat]
            let matNode = SCNNode(geometry: matPlane)
            matNode.simdPosition = SIMD3<Float>(0, 0, 0.008)
            container.addChildNode(matNode)

            let artPlane = SCNPlane(width: innerW, height: innerH)
            let artMat = SCNMaterial()
            artMat.diffuse.contents = cropped
            artMat.roughness.contents = 0.62
            artPlane.materials = [artMat]
            let artNode = SCNNode(geometry: artPlane)
            artNode.simdPosition = SIMD3<Float>(0, 0, 0.012)
            container.addChildNode(artNode)

            let matFrameThickness = max(CGFloat(0.016), min(w, h) * CGFloat(0.040))
            addFrameBars(to: container, width: w, height: h, thickness: matFrameThickness, depth: CGFloat(0.028), color: UIColor(white: 0.09, alpha: 1.0))
        }

        artNodes[artwork.id] = container
        artRootNode.addChildNode(container)
    }

    private func addFrameBars(
        to parent: SCNNode,
        width w: CGFloat,
        height h: CGFloat,
        thickness t: CGFloat,
        depth d: CGFloat,
        color: UIColor
    ) {
        let mat = SCNMaterial()
        mat.diffuse.contents = color
        mat.roughness.contents = 0.50

        let topBar = SCNBox(width: w + t * 2, height: t, length: d, chamferRadius: 0.001)
        topBar.materials = [mat]
        let topNode = SCNNode(geometry: topBar)
        topNode.simdPosition = SIMD3<Float>(0, Float((h + t) * 0.5), Float(d * 0.5))

        let botNode = SCNNode(geometry: topBar)
        botNode.simdPosition = SIMD3<Float>(0, -Float((h + t) * 0.5), Float(d * 0.5))

        let sideBar = SCNBox(width: t, height: h, length: d, chamferRadius: 0.001)
        sideBar.materials = [mat]
        let leftNode = SCNNode(geometry: sideBar)
        leftNode.simdPosition = SIMD3<Float>(-Float((w + t) * 0.5), 0, Float(d * 0.5))

        let rightNode = SCNNode(geometry: sideBar)
        rightNode.simdPosition = SIMD3<Float>(Float((w + t) * 0.5), 0, Float(d * 0.5))

        parent.addChildNode(topNode)
        parent.addChildNode(botNode)
        parent.addChildNode(leftNode)
        parent.addChildNode(rightNode)
    }

    private func cropImage(_ image: UIImage, toAspectRatio targetRatio: CGFloat) -> UIImage {
        let srcW = image.size.width
        let srcH = image.size.height
        guard srcW > 0, srcH > 0, targetRatio > 0 else { return image }
        let srcRatio = srcW / srcH
        if abs(srcRatio - targetRatio) < 0.02 { return image }

        let renderSize = CGSize(width: CGFloat(1024), height: max(CGFloat(128), (CGFloat(1024) / targetRatio).rounded()))
        let scale = max(renderSize.width / srcW, renderSize.height / srcH)
        let drawW = srcW * scale
        let drawH = srcH * scale
        let origin = CGPoint(x: (renderSize.width - drawW) * 0.5, y: (renderSize.height - drawH) * 0.5)

        let renderer = UIGraphicsImageRenderer(size: renderSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: origin, size: CGSize(width: drawW, height: drawH)))
        }
    }

    // MARK: - Preview Seed (Simulator / No-LiDAR Fallback)

    private func seedSimulatorPreview() {
        let sampleArt = [
            DetectedArtwork(
                id: UUID(),
                indexLabel: "ART 1",
                worldCenter: SIMD3<Float>(-0.48, 0.12, -1.6),
                worldNormal: SIMD3<Float>(0, 0, 1),
                worldCorners: [
                    SIMD3<Float>(-0.56, 0.22, -1.6),
                    SIMD3<Float>(-0.40, 0.22, -1.6),
                    SIMD3<Float>(-0.40, 0.02, -1.6),
                    SIMD3<Float>(-0.56, 0.02, -1.6)
                ],
                screenCorners: [
                    SIMD2<Float>(0.10, 0.26),
                    SIMD2<Float>(0.32, 0.26),
                    SIMD2<Float>(0.32, 0.44),
                    SIMD2<Float>(0.10, 0.44)
                ],
                widthMeters: 0.1524,
                heightMeters: 0.2032,
                areaSqMeters: 0.1524 * 0.2032,
                distanceMeters: 1.6,
                confidence: 0.94,
                lastSeenTimestamp: 0
            ),
            DetectedArtwork(
                id: UUID(),
                indexLabel: "ART 2",
                worldCenter: SIMD3<Float>(0.0, 0.10, -1.6),
                worldNormal: SIMD3<Float>(0, 0, 1),
                worldCorners: [
                    SIMD3<Float>(-0.15, 0.30, -1.6),
                    SIMD3<Float>(0.15, 0.30, -1.6),
                    SIMD3<Float>(0.15, -0.10, -1.6),
                    SIMD3<Float>(-0.15, -0.10, -1.6)
                ],
                screenCorners: [
                    SIMD2<Float>(0.36, 0.20),
                    SIMD2<Float>(0.65, 0.20),
                    SIMD2<Float>(0.65, 0.50),
                    SIMD2<Float>(0.36, 0.50)
                ],
                widthMeters: 0.3048,
                heightMeters: 0.4064,
                areaSqMeters: 0.3048 * 0.4064,
                distanceMeters: 1.6,
                confidence: 0.96,
                lastSeenTimestamp: 0
            ),
            DetectedArtwork(
                id: UUID(),
                indexLabel: "ART 3",
                worldCenter: SIMD3<Float>(0.48, 0.12, -1.6),
                worldNormal: SIMD3<Float>(0, 0, 1),
                worldCorners: [
                    SIMD3<Float>(0.38, 0.25, -1.6),
                    SIMD3<Float>(0.58, 0.25, -1.6),
                    SIMD3<Float>(0.58, -0.01, -1.6),
                    SIMD3<Float>(0.38, -0.01, -1.6)
                ],
                screenCorners: [
                    SIMD2<Float>(0.69, 0.24),
                    SIMD2<Float>(0.91, 0.24),
                    SIMD2<Float>(0.91, 0.45),
                    SIMD2<Float>(0.69, 0.45)
                ],
                widthMeters: 0.2032,
                heightMeters: 0.2540,
                areaSqMeters: 0.2032 * 0.2540,
                distanceMeters: 1.6,
                confidence: 0.92,
                lastSeenTimestamp: 0
            )
        ]
        artworks = sampleArt
        selectedArtworkID = sampleArt.first?.id
        syncBridgeArtworks()
    }

    // MARK: - ARSessionDelegate (Vision Rectangles + LiDAR Depth Fusion)

    nonisolated func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        handleAnchorsChanged(anchors)
    }

    nonisolated func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        handleAnchorsChanged(anchors)
    }

    nonisolated func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        let ids = anchors.map(\.identifier)
        bridge.lock.lock()
        for id in ids { bridge.latestPlanes.removeValue(forKey: id) }
        bridge.lock.unlock()
    }

    nonisolated private func handleAnchorsChanged(_ anchors: [ARAnchor]) {
        var newPlanes: [MeasuredPlaneInput] = []
        for a in anchors {
            if let plane = a as? ARPlaneAnchor {
                let c4 = plane.transform * SIMD4<Float>(plane.center.x, plane.center.y, plane.center.z, 1.0)
                let norm = simd_normalize(SIMD3<Float>(plane.transform.columns.1.x, plane.transform.columns.1.y, plane.transform.columns.1.z))
                newPlanes.append(
                    MeasuredPlaneInput(
                        id: plane.identifier,
                        center: SIMD3<Float>(c4.x, c4.y, c4.z),
                        normal: norm,
                        extent: SIMD2<Float>(plane.planeExtent.width, plane.planeExtent.height),
                        classification: MeshSemanticClass.wall.rawValue,
                        transform: plane.transform
                    )
                )
            }
        }
        guard !newPlanes.isEmpty else { return }
        bridge.lock.lock()
        for p in newPlanes { bridge.latestPlanes[p.id] = p }
        bridge.lock.unlock()
    }

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let cam = frame.camera
        let camT = cam.transform
        let res = cam.imageResolution
        let intr = cam.intrinsics
        let fxNorm = res.width > 0 ? Float(intr.columns.0.x) / Float(res.width) : 0.78
        let fyNorm = res.height > 0 ? Float(intr.columns.1.y) / Float(res.height) : 1.04
        let cxNorm = res.width > 0 ? Float(intr.columns.2.x) / Float(res.width) : 0.5
        let cyNorm = res.height > 0 ? Float(intr.columns.2.y) / Float(res.height) : 0.5

        bridge.lock.lock()
        let frozen = bridge.isFrozen
        let vpSize = bridge.viewportSize
        let activeFilter = bridge.countFilter
        let dismissed = bridge.dismissedCenters
        bridge.latestCameraTransform = camT
        bridge.latestIntrinsics = (fxNorm, fyNorm, cxNorm, cyNorm)

        // 1. Re-project tracked 3D wall corners every frame for rock-solid overlay sync
        var reprojected = bridge.trackedArtworks
        let hasTracked = !reprojected.isEmpty
        if hasTracked {
            for i in 0..<reprojected.count where reprojected[i].worldCorners.count == 4 {
                reprojected[i].screenCorners = reprojected[i].worldCorners.map { wp in
                    let sp = cam.projectPoint(wp, orientation: .portrait, viewportSize: vpSize)
                    return SIMD2<Float>(Float(sp.x / max(1, vpSize.width)), Float(sp.y / max(1, vpSize.height)))
                }
            }
            bridge.trackedArtworks = reprojected
        }
        let projectedSnapshot = reprojected

        let shouldRunVision = !frozen
            && !bridge.isVisionBusy
            && (frame.timestamp - bridge.lastAnalyzeTimestamp) >= 0.14
        if shouldRunVision {
            bridge.isVisionBusy = true
            bridge.lastAnalyzeTimestamp = frame.timestamp
        }
        let planes = Array(bridge.latestPlanes.values)
        bridge.lock.unlock()

        if hasTracked {
            Task { @MainActor [weak self] in
                self?.applyScreenCornerUpdates(projectedSnapshot)
            }
        }

        guard shouldRunVision else { return }

        guard let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth else {
            bridge.lock.lock()
            bridge.isVisionBusy = false
            bridge.lock.unlock()
            return
        }

        let depthGrid = extractPortraitDepthGrid(
            from: depthData.depthMap,
            confidenceBuffer: depthData.confidenceMap
        )

        bridge.lock.lock()
        bridge.latestDepthGrid = depthGrid
        bridge.lock.unlock()

        let packet = VisionWorkPacket(
            pixelBuffer: frame.capturedImage,
            camera: cam,
            depthGrid: depthGrid,
            planes: planes,
            intrinsics: (fxNorm, fyNorm, cxNorm, cyNorm),
            cameraTransform: camT,
            timestamp: frame.timestamp,
            viewportSize: vpSize,
            countFilter: activeFilter,
            dismissedCenters: dismissed
        )

        visionQueue.async { [weak self] in
            self?.runVisionArtworkDetection(packet: packet)
        }
    }

    private func applyScreenCornerUpdates(_ updated: [DetectedArtwork]) {
        guard !updated.isEmpty else { return }
        var byID: [UUID: [SIMD2<Float>]] = [:]
        for u in updated { byID[u.id] = u.screenCorners }
        for idx in 0..<artworks.count {
            if let corners = byID[artworks[idx].id] {
                artworks[idx].screenCorners = corners
            }
        }
    }

    nonisolated private func runVisionArtworkDetection(packet: VisionWorkPacket) {
        defer {
            bridge.lock.lock()
            bridge.isVisionBusy = false
            bridge.lock.unlock()
        }

        let request = VNDetectRectanglesRequest()
        request.maximumObservations = 10
        request.minimumConfidence = 0.65
        request.minimumSize = 0.07
        request.minimumAspectRatio = 0.28
        request.quadratureTolerance = 16.0

        let handler = VNImageRequestHandler(cvPixelBuffer: packet.pixelBuffer, orientation: .right, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return
        }

        let observations = request.results ?? []
        let visionRects: [VisionRectInput] = observations.map { obs in
            // Vision uses bottom-left origin on oriented portrait image; convert to top-left origin [0, 1]
            VisionRectInput(
                topLeft: SIMD2<Float>(Float(obs.topLeft.x), Float(1.0 - obs.topLeft.y)),
                topRight: SIMD2<Float>(Float(obs.topRight.x), Float(1.0 - obs.topRight.y)),
                bottomRight: SIMD2<Float>(Float(obs.bottomRight.x), Float(1.0 - obs.bottomRight.y)),
                bottomLeft: SIMD2<Float>(Float(obs.bottomLeft.x), Float(1.0 - obs.bottomLeft.y)),
                confidence: obs.confidence
            )
        }

        let minDim: Float = (packet.countFilter == .auto) ? 0.1016 : 0.06
        let measured = WallArtAnalyzer.measureVisionRectangles(
            rects: visionRects,
            depths: packet.depthGrid,
            width: gridWidth,
            height: gridHeight,
            planes: packet.planes,
            fxNorm: packet.intrinsics.fx,
            fyNorm: packet.intrinsics.fy,
            cxNorm: packet.intrinsics.cx,
            cyNorm: packet.intrinsics.cy,
            cameraTransform: packet.cameraTransform,
            timestamp: packet.timestamp,
            minDimensionMeters: minDim,
            dismissedCenters: packet.dismissedCenters
        )

        let maxCount: Int? = (packet.countFilter == .auto) ? nil : packet.countFilter.rawValue

        bridge.lock.lock()
        let prev = bridge.trackedArtworks
        var merged = WallArtAnalyzer.reconcileDetections(
            existing: prev,
            incoming: measured,
            timestamp: packet.timestamp,
            maxAutoCount: maxCount
        )
        let vpSize = bridge.viewportSize
        for i in 0..<merged.count where merged[i].worldCorners.count == 4 {
            merged[i].screenCorners = merged[i].worldCorners.map { wp in
                let sp = packet.camera.projectPoint(wp, orientation: .portrait, viewportSize: vpSize)
                return SIMD2<Float>(Float(sp.x / max(1, vpSize.width)), Float(sp.y / max(1, vpSize.height)))
            }
        }
        bridge.trackedArtworks = merged
        let mergedSnapshot = merged
        bridge.lock.unlock()

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.artworks = mergedSnapshot
            if let sel = self.selectedArtworkID, !mergedSnapshot.contains(where: { $0.id == sel }) {
                self.selectedArtworkID = mergedSnapshot.first?.id
            }
            if mergedSnapshot.isEmpty {
                self.trackingMessage = "Aim at framed art or tap Pin to mark a spot"
            } else if mergedSnapshot.count == 1 {
                self.trackingMessage = "1 piece ready · drag a photo onto it to swap"
            } else {
                self.trackingMessage = "\(mergedSnapshot.count) pieces ready · drag photos to swap or move"
            }
        }
    }

    nonisolated private func extractPortraitDepthGrid(
        from depthBuffer: CVPixelBuffer,
        confidenceBuffer: CVPixelBuffer?
    ) -> [Float] {
        CVPixelBufferLockBaseAddress(depthBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthBuffer, .readOnly) }

        guard let depthBase = CVPixelBufferGetBaseAddress(depthBuffer) else {
            return [Float](repeating: 0, count: gridWidth * gridHeight)
        }

        let srcW = CVPixelBufferGetWidth(depthBuffer)
        let srcH = CVPixelBufferGetHeight(depthBuffer)
        let rowFloats = CVPixelBufferGetBytesPerRow(depthBuffer) / MemoryLayout<Float>.stride
        let ptr = depthBase.assumingMemoryBound(to: Float.self)

        var confPtr: UnsafePointer<UInt8>?
        var confRowBytes = 0
        if let confidenceBuffer {
            CVPixelBufferLockBaseAddress(confidenceBuffer, .readOnly)
            if let base = CVPixelBufferGetBaseAddress(confidenceBuffer) {
                confPtr = UnsafePointer(base.assumingMemoryBound(to: UInt8.self))
                confRowBytes = CVPixelBufferGetBytesPerRow(confidenceBuffer)
            }
        }
        defer {
            if let confidenceBuffer {
                CVPixelBufferUnlockBaseAddress(confidenceBuffer, .readOnly)
            }
        }

        var grid = [Float](repeating: 0, count: gridWidth * gridHeight)
        for gy in 0..<gridHeight {
            let ny = (Float(gy) + 0.5) / Float(gridHeight)
            let sx = min(srcW - 1, max(0, Int(ny * Float(srcW))))
            for gx in 0..<gridWidth {
                let nx = (Float(gx) + 0.5) / Float(gridWidth)
                let sy = min(srcH - 1, max(0, Int((1.0 - nx) * Float(srcH))))
                if let confPtr {
                    let conf = confPtr[sy * confRowBytes + sx]
                    if conf == 0 { continue }
                }
                let d = ptr[sy * rowFloats + sx]
                if d.isFinite && d > 0.14 && d < 6.0 {
                    grid[gy * gridWidth + gx] = d
                }
            }
        }
        return grid
    }
}
