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
}

@MainActor
final class WallArtStudioManager: NSObject, ObservableObject, ARSessionDelegate {
    @Published var unit: ArtMeasurementUnit = .inches
    @Published var hideOverlays: Bool = false
    @Published var isFrozen: Bool = false {
        didSet {
            bridge.lock.lock()
            bridge.isFrozen = isFrozen
            bridge.lock.unlock()
        }
    }

    @Published private(set) var artworks: [DetectedArtwork] = []
    @Published var selectedArtworkID: UUID?
    @Published private(set) var trackingMessage: String = "Point camera at framed art on a wall"
    @Published private(set) var snapshotSavedToast: Bool = false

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
        super.init()
        arSession.delegate = self
    }

    var selectedArtwork: DetectedArtwork? {
        guard let id = selectedArtworkID else { return nil }
        return artworks.first { $0.id == id }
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
            trackingMessage = "Wall Art AR requires an iPhone or iPad with ARKit"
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
        trackingMessage = "Simulator Gallery Preview — tap a painting to swap art"
        seedSimulatorPreview()
        #endif
    }

    func stop() {
        UIApplication.shared.isIdleTimerDisabled = false
        arSession.pause()
    }

    // MARK: - Selection & Artwork Replacement Controls

    func selectArtwork(at normalizedPoint: SIMD2<Float>) {
        // 1. Exact quad hit test first
        if let hit = artworks.first(where: { WallArtAnalyzer.pointInQuad(normalizedPoint, quad: $0.screenCorners) }) {
            selectedArtworkID = hit.id
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            return
        }
        // 2. Nearest center fallback within modest tap radius
        var bestID: UUID?
        var bestDist: Float = 0.14
        for art in artworks where !art.screenCorners.isEmpty {
            let cx = art.screenCorners.map(\.x).reduce(0, +) / Float(art.screenCorners.count)
            let cy = art.screenCorners.map(\.y).reduce(0, +) / Float(art.screenCorners.count)
            let d = hypotf(cx - normalizedPoint.x, cy - normalizedPoint.y)
            if d < bestDist {
                bestDist = d
                bestID = art.id
            }
        }
        selectedArtworkID = bestID
        if bestID != nil {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    func applyReplacementPhoto(_ image: UIImage, to artworkID: UUID) {
        guard let idx = artworks.firstIndex(where: { $0.id == artworkID }) else { return }
        replacementImages[artworkID] = image
        artworks[idx].hasReplacementArt = true
        artworks[idx].isLocked = true
        syncBridgeArtworks()
        rebuildArtNode(for: artworks[idx], image: image)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    func placeNewArtOnWall(image: UIImage, defaultPreset: StandardCanvasSize = .size16x20) {
        bridge.lock.lock()
        let camT = bridge.latestCameraTransform
        let intr = bridge.latestIntrinsics
        let depths = bridge.latestDepthGrid
        let planes = Array(bridge.latestPlanes.values)
        bridge.lock.unlock()

        let camPos = SIMD3<Float>(camT.columns.3.x, camT.columns.3.y, camT.columns.3.z)
        let centerCorners = [
            SIMD2<Float>(0.36, 0.34),
            SIMD2<Float>(0.64, 0.34),
            SIMD2<Float>(0.64, 0.62),
            SIMD2<Float>(0.36, 0.62)
        ]

        let wallHit = WallArtAnalyzer.fitWallPlane(
            depths: depths,
            width: gridWidth,
            height: gridHeight,
            rectCornersNorm: centerCorners,
            planes: planes,
            fxNorm: intr.fx,
            fyNorm: intr.fy,
            cxNorm: intr.cx,
            cyNorm: intr.cy,
            cameraTransform: camT
        )

        let centerWorld: SIMD3<Float>
        let wallNormal: SIMD3<Float>
        if let wallHit {
            centerWorld = wallHit.point
            wallNormal = wallHit.normal
        } else {
            let forward = -SIMD3<Float>(camT.columns.2.x, camT.columns.2.y, camT.columns.2.z)
            centerWorld = camPos + simd_normalize(forward) * 1.65
            wallNormal = -simd_normalize(forward)
        }

        let dim = defaultPreset.dimensionsMeters(matchingAspectOf: Float(image.size.width), height: Float(image.size.height))
            ?? SIMD2<Float>(0.4064, 0.508)
        let worldUp = SIMD3<Float>(0, 1, 0)
        var right = simd_cross(worldUp, wallNormal)
        if simd_length_squared(right) < 1e-6 {
            right = SIMD3<Float>(1, 0, 0)
        } else {
            right = simd_normalize(right)
        }
        let up = simd_normalize(simd_cross(wallNormal, right))
        let hw = dim.x * 0.5
        let hh = dim.y * 0.5
        let cornersWorld = [
            centerWorld - right * hw + up * hh,
            centerWorld + right * hw + up * hh,
            centerWorld + right * hw - up * hh,
            centerWorld - right * hw - up * hh
        ]
        let screenCorners: [SIMD2<Float>] = isLiDARSupported
            ? cornersWorld.map { projectToNormalized($0) }
            : [
                SIMD2<Float>(0.32, 0.28),
                SIMD2<Float>(0.68, 0.28),
                SIMD2<Float>(0.68, 0.66),
                SIMD2<Float>(0.32, 0.66)
            ]

        let newArt = DetectedArtwork(
            id: UUID(),
            indexLabel: "ART \(artworks.count + 1)",
            worldCenter: centerWorld,
            worldNormal: wallNormal,
            worldCorners: cornersWorld,
            screenCorners: screenCorners,
            widthMeters: dim.x,
            heightMeters: dim.y,
            areaSqMeters: dim.x * dim.y,
            distanceMeters: simd_length(centerWorld - camPos),
            confidence: 1.0,
            lastSeenTimestamp: CACurrentMediaTime(),
            isLocked: true,
            hasReplacementArt: true,
            frameStyle: .galleryBlack,
            sizePreset: defaultPreset,
            scaleMultiplier: 1.0
        )

        artworks.append(newArt)
        selectedArtworkID = newArt.id
        replacementImages[newArt.id] = image
        syncBridgeArtworks()
        rebuildArtNode(for: newArt, image: image)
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
        syncBridgeArtworks()
        if let img = replacementImages[id] {
            rebuildArtNode(for: artworks[idx], image: img)
        }
    }

    func updateSelectedScale(_ scale: Float) {
        guard let id = selectedArtworkID,
              let idx = artworks.firstIndex(where: { $0.id == id }) else { return }
        artworks[idx].scaleMultiplier = max(0.5, min(1.6, scale))
        syncBridgeArtworks()
        if let img = replacementImages[id] {
            rebuildArtNode(for: artworks[idx], image: img)
        }
    }

    func toggleLockSelected() {
        guard let id = selectedArtworkID,
              let idx = artworks.firstIndex(where: { $0.id == id }) else { return }
        artworks[idx].isLocked.toggle()
        syncBridgeArtworks()
    }

    func removeReplacementArt(for id: UUID) {
        guard let idx = artworks.firstIndex(where: { $0.id == id }) else { return }
        artworks[idx].hasReplacementArt = false
        artworks[idx].isLocked = false
        artworks[idx].scaleMultiplier = 1.0
        artworks[idx].sizePreset = .matchDetected
        replacementImages.removeValue(forKey: id)
        artNodes[id]?.removeFromParentNode()
        artNodes.removeValue(forKey: id)
        syncBridgeArtworks()
    }

    func clearAllReplacements() {
        for i in 0..<artworks.count {
            artworks[i].hasReplacementArt = false
            artworks[i].isLocked = false
            artworks[i].scaleMultiplier = 1.0
            artworks[i].sizePreset = .matchDetected
        }
        replacementImages.removeAll()
        for (_, node) in artNodes {
            node.removeFromParentNode()
        }
        artNodes.removeAll()
        syncBridgeArtworks()
    }

    func replacementImage(for id: UUID) -> UIImage? {
        replacementImages[id]
    }

    func saveWallSnapshot() {
        guard let snap = scnView?.snapshot() else { return }
        UIImageWriteToSavedPhotosAlbum(snap, nil, nil, nil)
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        snapshotSavedToast = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            self?.snapshotSavedToast = false
        }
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

    // MARK: - Simulator Preview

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
                widthMeters: 0.1524,   // 6 in
                heightMeters: 0.2032,  // 8 in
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
                widthMeters: 0.3048,   // 12 in
                heightMeters: 0.4064,  // 16 in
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
                widthMeters: 0.2032,   // 8 in
                heightMeters: 0.2540,  // 10 in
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
        bridge.latestCameraTransform = camT
        bridge.latestIntrinsics = (fxNorm, fyNorm, cxNorm, cyNorm)

        // 1. Re-project currently tracked 3D wall corners every frame for rock-solid overlay tracking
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
            viewportSize: vpSize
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
        request.minimumConfidence = 0.52
        request.minimumSize = 0.06
        request.minimumAspectRatio = 0.25
        request.quadratureTolerance = 22.0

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
            timestamp: packet.timestamp
        )

        bridge.lock.lock()
        let prev = bridge.trackedArtworks
        var merged = WallArtAnalyzer.reconcileDetections(
            existing: prev,
            incoming: measured,
            timestamp: packet.timestamp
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
            } else if self.selectedArtworkID == nil {
                self.selectedArtworkID = mergedSnapshot.first?.id
            }
            if mergedSnapshot.isEmpty {
                self.trackingMessage = "Aim at framed paintings or posters on a wall"
            } else if mergedSnapshot.count == 1 {
                self.trackingMessage = "1 artwork measured · tap it or pick a photo to swap"
            } else {
                self.trackingMessage = "\(mergedSnapshot.count) artworks measured simultaneously · tap one to edit"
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
