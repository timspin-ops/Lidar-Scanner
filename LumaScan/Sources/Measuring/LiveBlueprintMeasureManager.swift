import ARKit
import Combine
import Foundation
import SceneKit
import UIKit
import simd

private final class MeasurePipelineBridge: @unchecked Sendable {
    let lock = NSLock()
    var isFrozen = false
    var viewportSize = CGSize(width: 390, height: 844)
    var interfaceOrientation: UIInterfaceOrientation = .portrait
    var latestPlanes: [UUID: MeasuredPlaneInput] = [:]
    var latestDepthGrid: [Float] = []
    var latestCameraTransform = matrix_identity_float4x4
    var latestIntrinsics: (fx: Float, fy: Float, cx: Float, cy: Float) = (0.78, 1.04, 0.5, 0.5)
    var lastAnalyzeTimestamp: TimeInterval = 0
    var latestCrosshairWorld: SIMD3<Float>?
    var latestCrosshairDist: Float?
    var latestCrosshairAngle: Float?
    var smoothedTarget: LiveTargetMeasurement?
    var targetLastSeenTimestamp: TimeInterval = 0
    var latestTargetWorldCorners: [SIMD3<Float>] = []
    var latestSceneFeatureCorners: [[SIMD3<Float>]] = []
    var lockedSnapshots: [(id: UUID, measurement: LiveTargetMeasurement)] = []
    var pinnedIDsAndPositions: [(id: UUID, worldPos: SIMD3<Float>)] = []
}

@MainActor
final class LiveBlueprintMeasureManager: NSObject, ObservableObject, ARSessionDelegate {
    @Published var viewStyle: BlueprintViewStyle = .cameraAR {
        didSet { applyViewStyle() }
    }
    @Published var unit: MeasurementUnit = .metric
    @Published var isFrozen: Bool = false {
        didSet {
            bridge.lock.lock()
            bridge.isFrozen = isFrozen
            bridge.lock.unlock()
        }
    }

    @Published private(set) var crosshairDistanceMeters: Float?
    @Published private(set) var crosshairSurfaceAngleDeg: Float?
    @Published private(set) var targetMeasurement: LiveTargetMeasurement?
    @Published private(set) var sceneFeatures: [LiveTargetMeasurement] = []
    @Published private(set) var lockedFeatures: [LockedBlueprintFeature] = []
    @Published private(set) var stairMeasurement: StairMeasurement?
    @Published private(set) var cornerAngle: CornerAngleMeasurement?
    @Published private(set) var pinnedPoints: [PinnedPoint] = []
    @Published private(set) var closePolygon: Bool = false
    @Published private(set) var pinnedSummary = PinnedMeasurementSummary(
        segments: [],
        vertexAngles: [],
        totalLengthMeters: 0,
        polygonAreaSqMeters: nil,
        isClosedPolygon: false
    )
    @Published private(set) var trackingMessage: String = "Aim at a doorway, wall, stairs, or object"

    let isLiDARSupported: Bool = {
        #if !targetEnvironment(simulator)
        return ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
            || ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth)
        #else
        return false
        #endif
    }()

    let arSession = ARSession()
    nonisolated private let bridge = MeasurePipelineBridge()

    private weak var scnView: ARSCNView?
    private var defaultCameraBackground: Any?
    private var meshNodes: [UUID: SCNNode] = [:]
    private let blueprintRootNode = SCNNode()

    nonisolated private let gridWidth = 48
    nonisolated private let gridHeight = 36

    override init() {
        super.init()
        arSession.delegate = self
    }

    func attachSceneView(_ view: ARSCNView, initialBackground: Any?) {
        self.scnView = view
        if defaultCameraBackground == nil {
            defaultCameraBackground = initialBackground
        }
        if blueprintRootNode.parent == nil {
            view.scene.rootNode.addChildNode(blueprintRootNode)
        }
        applyViewStyle()
    }

    func updateViewportSize(_ size: CGSize) {
        guard size.width > 10, size.height > 10 else { return }
        let orient = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.interfaceOrientation }
            .first ?? (size.width > size.height ? .landscapeRight : .portrait)
        bridge.lock.lock()
        bridge.viewportSize = size
        bridge.interfaceOrientation = orient
        bridge.lock.unlock()
    }

    func realignToLiveCamera() {
        bridge.lock.lock()
        bridge.latestPlanes.removeAll()
        bridge.smoothedTarget = nil
        bridge.targetLastSeenTimestamp = 0
        bridge.latestTargetWorldCorners.removeAll()
        bridge.latestSceneFeatureCorners.removeAll()
        bridge.lastAnalyzeTimestamp = 0
        bridge.lock.unlock()

        for (_, node) in meshNodes {
            node.removeFromParentNode()
        }
        meshNodes.removeAll()

        targetMeasurement = nil
        sceneFeatures = []
        stairMeasurement = nil
        cornerAngle = nil
        trackingMessage = "Re-aligned to live camera"

        #if !targetEnvironment(simulator)
        if ARWorldTrackingConfiguration.isSupported {
            let config = ARWorldTrackingConfiguration()
            if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
                config.frameSemantics.insert(.smoothedSceneDepth)
            } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
                config.frameSemantics.insert(.sceneDepth)
            }
            if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
                config.sceneReconstruction = .meshWithClassification
            } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
                config.sceneReconstruction = .mesh
            }
            config.planeDetection = [.horizontal, .vertical]
            config.environmentTexturing = .none
            arSession.run(config, options: [.resetTracking, .removeExistingAnchors])
        }
        #else
        seedSimulatorPreview()
        #endif

        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    func start() {
        UIApplication.shared.isIdleTimerDisabled = true
        #if !targetEnvironment(simulator)
        guard ARWorldTrackingConfiguration.isSupported else {
            trackingMessage = "Live LiDAR measurement requires iPhone Pro / iPad Pro"
            return
        }
        let config = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            config.frameSemantics.insert(.smoothedSceneDepth)
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
        config.planeDetection = [.horizontal, .vertical]
        config.environmentTexturing = .none
        arSession.run(config, options: [.resetTracking, .removeExistingAnchors])
        #else
        trackingMessage = "Simulator Preview — tap Drop Pin to test 3D tape & area math"
        seedSimulatorPreview()
        #endif
    }

    func stop() {
        UIApplication.shared.isIdleTimerDisabled = false
        arSession.pause()
    }

    private func applyViewStyle() {
        guard let view = scnView else { return }
        switch viewStyle {
        case .cameraAR:
            view.scene.background.contents = defaultCameraBackground
            blueprintRootNode.opacity = 0.20
        case .nightBlueprint:
            view.scene.background.contents = UIColor(red: 0.015, green: 0.048, blue: 0.125, alpha: 1.0)
            blueprintRootNode.opacity = 0.96
        }
    }

    // MARK: - Interactive Laser Tape Pins

    func dropPinAtCrosshair() {
        bridge.lock.lock()
        let worldPt = bridge.latestCrosshairWorld
        bridge.lock.unlock()

        let chosenWorld: SIMD3<Float>
        if let worldPt {
            chosenWorld = worldPt
        } else {
            // Simulator or uninitialized fallback: place test vertices cleanly around 1.5m ahead
            let idx = pinnedPoints.count
            let offsets: [SIMD3<Float>] = [
                SIMD3<Float>(-0.45, -0.35, -1.5),
                SIMD3<Float>(0.45, -0.35, -1.5),
                SIMD3<Float>(0.45, 0.45, -1.5),
                SIMD3<Float>(-0.45, 0.45, -1.5)
            ]
            chosenWorld = offsets[idx % offsets.count]
        }

        let normCoords: SIMD2<Float> = {
            if arSession.currentFrame != nil {
                return SIMD2<Float>(0.5, 0.5)
            } else {
                return SIMD2<Float>(
                    max(0.15, min(0.85, 0.5 + chosenWorld.x * 0.4)),
                    max(0.20, min(0.75, 0.5 - chosenWorld.y * 0.4))
                )
            }
        }()

        pinnedPoints.append(PinnedPoint(worldPosition: chosenWorld, screenPosition: normCoords))
        syncPinnedState()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    func pinID(near normalizedPoint: SIMD2<Float>, maxRadius: Float = 0.085) -> UUID? {
        var bestID: UUID?
        var bestDist = maxRadius
        for p in pinnedPoints {
            guard let sp = p.screenPosition else { continue }
            let d = hypotf(sp.x - normalizedPoint.x, sp.y - normalizedPoint.y)
            if d <= bestDist {
                bestDist = d
                bestID = p.id
            }
        }
        return bestID
    }

    func movePin(_ pinID: UUID, to normalizedPoint: SIMD2<Float>) {
        guard let idx = pinnedPoints.firstIndex(where: { $0.id == pinID }) else { return }

        guard arSession.currentFrame != nil else {
            // Simulator preview fallback: move in Z = -1.5m reference plane
            let x = (normalizedPoint.x - 0.5) / 0.4
            let y = (0.5 - normalizedPoint.y) / 0.4
            pinnedPoints[idx].worldPosition = SIMD3<Float>(x, y, -1.5)
            pinnedPoints[idx].screenPosition = normalizedPoint
            syncPinnedState()
            return
        }

        bridge.lock.lock()
        let grid = bridge.latestDepthGrid
        let camT = bridge.latestCameraTransform
        let intr = bridge.latestIntrinsics
        let planes = Array(bridge.latestPlanes.values)
        let uiOrient = bridge.interfaceOrientation
        bridge.lock.unlock()

        let portraitPt = WallArtAnalyzer.viewportToPortraitNormalized(normalizedPoint, orientation: uiOrient)
        let camPos = SIMD3<Float>(camT.columns.3.x, camT.columns.3.y, camT.columns.3.z)
        let ray = WallArtAnalyzer.rayDirectionPortraitNormalized(
            nx: portraitPt.x,
            ny: portraitPt.y,
            fxNorm: intr.fx,
            fyNorm: intr.fy,
            cxNorm: intr.cx,
            cyNorm: intr.cy,
            cameraTransform: camT
        )

        var resolvedWorld: SIMD3<Float>?

        // 1. Sample LiDAR depth at the dragged normalized screen point if valid
        if grid.count >= gridWidth * gridHeight {
            let gx = min(gridWidth - 1, max(0, Int((portraitPt.x * Float(gridWidth)).rounded(.down))))
            let gy = min(gridHeight - 1, max(0, Int((portraitPt.y * Float(gridHeight)).rounded(.down))))
            let d = grid[gy * gridWidth + gx]
            if d.isFinite && d > 0.14 && d < 6.0 {
                resolvedWorld = WallArtAnalyzer.unprojectPortraitNormalized(
                    nx: portraitPt.x,
                    ny: portraitPt.y,
                    depthMeters: d,
                    fxNorm: intr.fx,
                    fyNorm: intr.fy,
                    cxNorm: intr.cx,
                    cyNorm: intr.cy,
                    cameraTransform: camT
                )
            }
        }

        // 2. Raycast against detected ARKit planes (standard iPhones & plane-locked corners)
        if resolvedWorld == nil {
            var bestT: Float = 6.5
            for p in planes {
                if let t = WallArtAnalyzer.intersectRayWithPlane(
                    rayOrigin: camPos,
                    rayDir: ray,
                    planePoint: p.center,
                    planeNormal: p.normal
                ), t < bestT {
                    let hit = camPos + ray * t
                    let local = p.transform.inverse * SIMD4<Float>(hit.x, hit.y, hit.z, 1.0)
                    if abs(local.x) <= max(0.35, p.extent.x * 0.70) && abs(local.z) <= max(0.35, p.extent.y * 0.70) {
                        bestT = t
                        resolvedWorld = hit
                    }
                }
            }
        }

        // 3. Preserve existing pin distance along the new ray as final smooth fallback
        let existingDist = max(0.35, simd_length(pinnedPoints[idx].worldPosition - camPos))
        pinnedPoints[idx].worldPosition = resolvedWorld ?? (camPos + ray * existingDist)
        pinnedPoints[idx].screenPosition = normalizedPoint
        syncPinnedState()
    }

    func undoLastPin() {
        guard !pinnedPoints.isEmpty else { return }
        pinnedPoints.removeLast()
        if pinnedPoints.count < 3 {
            closePolygon = false
        }
        syncPinnedState()
    }

    func clearPins() {
        pinnedPoints.removeAll()
        closePolygon = false
        syncPinnedState()
    }

    func toggleClosePolygon() {
        guard pinnedPoints.count >= 3 else { return }
        closePolygon.toggle()
        syncPinnedState()
    }

    func lockCurrentTargetToBlueprint() {
        guard let current = targetMeasurement else { return }
        let entry = LockedBlueprintFeature(
            id: UUID(),
            measurement: current,
            projectedCorners: current.cornerScreenPoints
        )
        lockedFeatures.append(entry)
        syncLockedFeaturesBridge()
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
    }

    func clearLockedFeatures() {
        lockedFeatures.removeAll()
        syncLockedFeaturesBridge()
    }

    private func syncLockedFeaturesBridge() {
        let items = lockedFeatures.map { ($0.id, $0.measurement) }
        bridge.lock.lock()
        bridge.lockedSnapshots = items
        bridge.lock.unlock()
    }

    private func syncPinnedState() {
        pinnedSummary = LiveMeasurementAnalyzer.computePinnedSummary(
            points: pinnedPoints,
            closePolygon: closePolygon
        )
        let bridgeList = pinnedPoints.map { ($0.id, $0.worldPosition) }
        bridge.lock.lock()
        bridge.pinnedIDsAndPositions = bridgeList
        bridge.lock.unlock()
    }

    private func seedSimulatorPreview() {
        let simTarget = LiveTargetMeasurement(
            kind: .doorway,
            label: "Doorway Opening",
            widthMeters: 0.84,
            heightMeters: 2.04,
            thicknessMeters: 0.14,
            areaSqMeters: 1.71,
            distanceMeters: 1.65,
            surfaceAngleDeg: 90.0,
            confidence: 0.92,
            cornerAnglesDeg: [90, 90, 90, 90],
            edgeLengthsMeters: [0.84, 2.04, 0.84, 2.04],
            cornerScreenPoints: [
                SIMD2<Float>(0.30, 0.18),
                SIMD2<Float>(0.70, 0.18),
                SIMD2<Float>(0.70, 0.72),
                SIMD2<Float>(0.30, 0.72)
            ],
            worldCenter: SIMD3<Float>(0, 0, -1.65),
            worldCorners: [
                SIMD3<Float>(-0.42, 1.02, -1.65),
                SIMD3<Float>(0.42, 1.02, -1.65),
                SIMD3<Float>(0.42, -1.02, -1.65),
                SIMD3<Float>(-0.42, -1.02, -1.65)
            ]
        )
        let adjacentWall = LiveTargetMeasurement(
            kind: .wall,
            label: "Wall Surface",
            widthMeters: 1.35,
            heightMeters: 2.40,
            thicknessMeters: nil,
            areaSqMeters: 3.24,
            distanceMeters: 1.85,
            surfaceAngleDeg: 90.0,
            confidence: 0.88,
            cornerAnglesDeg: [90, 90, 90, 90],
            edgeLengthsMeters: [1.35, 2.40, 1.35, 2.40],
            cornerScreenPoints: [
                SIMD2<Float>(0.06, 0.15),
                SIMD2<Float>(0.27, 0.17),
                SIMD2<Float>(0.27, 0.75),
                SIMD2<Float>(0.06, 0.77)
            ],
            worldCenter: SIMD3<Float>(-1.1, 0, -1.85)
        )
        targetMeasurement = simTarget
        sceneFeatures = [adjacentWall]
        crosshairDistanceMeters = 1.65
        crosshairSurfaceAngleDeg = 90.0
    }

    // MARK: - 3D Blueprint Wireframe Mesh Nodes

    private func updateBlueprintMeshNodes(for anchors: [ARMeshAnchor]) {
        for anchor in anchors {
            let geom = anchor.geometry
            let vSrc = geom.vertices
            let fElem = geom.faces
            guard vSrc.count > 0, fElem.count > 0 else { continue }

            let vData = Data(
                bytes: vSrc.buffer.contents().advanced(by: vSrc.offset),
                count: vSrc.count * vSrc.stride
            )
            let vSource = SCNGeometrySource(
                data: vData,
                semantic: .vertex,
                vectorCount: vSrc.count,
                usesFloatComponents: true,
                componentsPerVector: 3,
                bytesPerComponent: 4,
                dataOffset: 0,
                dataStride: vSrc.stride
            )

            let fData = Data(
                bytes: fElem.buffer.contents(),
                count: fElem.count * fElem.indexCountPerPrimitive * fElem.bytesPerIndex
            )
            let element = SCNGeometryElement(
                data: fData,
                primitiveType: .triangles,
                primitiveCount: fElem.count,
                bytesPerIndex: fElem.bytesPerIndex
            )

            let lineColor = dominantBlueprintColor(for: geom)
            let material = SCNMaterial()
            material.diffuse.contents = lineColor
            material.emission.contents = lineColor
            material.fillMode = .lines
            material.lightingModel = .constant
            material.isDoubleSided = true

            let scnGeom = SCNGeometry(sources: [vSource], elements: [element])
            scnGeom.materials = [material]

            let node: SCNNode
            if let existing = meshNodes[anchor.identifier] {
                node = existing
            } else {
                node = SCNNode()
                meshNodes[anchor.identifier] = node
                blueprintRootNode.addChildNode(node)
            }
            node.geometry = scnGeom
            node.simdTransform = anchor.transform
        }
    }

    private func dominantBlueprintColor(for geom: ARMeshGeometry) -> UIColor {
        guard let cSrc = geom.classification, geom.faces.count > 0 else {
            return UIColor(red: 0.16, green: 0.85, blue: 1.0, alpha: 1.0)
        }
        let ptr = cSrc.buffer.contents().advanced(by: cSrc.offset)
        var counts = [UInt8: Int]()
        let step = max(1, geom.faces.count / 24)
        for i in stride(from: 0, to: geom.faces.count, by: step) {
            let cls = ptr.advanced(by: i * cSrc.stride).assumingMemoryBound(to: UInt8.self).pointee
            if cls != 0 {
                counts[cls, default: 0] += 1
            }
        }
        let topCls = counts.max(by: { $0.value < $1.value })?.key ?? 0
        switch topCls {
        case MeshSemanticClass.door.rawValue, MeshSemanticClass.window.rawValue:
            return UIColor(red: 1.0, green: 0.76, blue: 0.18, alpha: 1.0) // Amber openings
        case MeshSemanticClass.table.rawValue, MeshSemanticClass.seat.rawValue:
            return UIColor(red: 0.25, green: 0.96, blue: 0.74, alpha: 1.0) // Mint horizontal/stairs
        case MeshSemanticClass.floor.rawValue, MeshSemanticClass.ceiling.rawValue:
            return UIColor(red: 0.18, green: 0.45, blue: 0.95, alpha: 1.0) // Blueprint cobalt floor
        default:
            return UIColor(red: 0.16, green: 0.85, blue: 1.0, alpha: 1.0) // Bright CAD cyan walls
        }
    }

    // MARK: - ARSessionDelegate (Real-Time Depth + Plane Measurement)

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

        let meshIDs = anchors.compactMap { ($0 as? ARMeshAnchor)?.identifier }
        if !meshIDs.isEmpty {
            Task { @MainActor [weak self] in
                guard let self else { return }
                for id in meshIDs {
                    self.meshNodes[id]?.removeFromParentNode()
                    self.meshNodes.removeValue(forKey: id)
                }
            }
        }
    }

    nonisolated private func handleAnchorsChanged(_ anchors: [ARAnchor]) {
        var newPlanes: [MeasuredPlaneInput] = []
        for a in anchors {
            if let plane = a as? ARPlaneAnchor {
                let c4 = plane.transform * SIMD4<Float>(plane.center.x, plane.center.y, plane.center.z, 1.0)
                let norm = simd_normalize(SIMD3<Float>(plane.transform.columns.1.x, plane.transform.columns.1.y, plane.transform.columns.1.z))
                let clsRaw: UInt8
                switch plane.classification {
                case .wall: clsRaw = MeshSemanticClass.wall.rawValue
                case .floor: clsRaw = MeshSemanticClass.floor.rawValue
                case .ceiling: clsRaw = MeshSemanticClass.ceiling.rawValue
                case .table: clsRaw = MeshSemanticClass.table.rawValue
                case .seat: clsRaw = MeshSemanticClass.seat.rawValue
                case .window: clsRaw = MeshSemanticClass.window.rawValue
                case .door: clsRaw = MeshSemanticClass.door.rawValue
                default: clsRaw = MeshSemanticClass.none.rawValue
                }
                newPlanes.append(
                    MeasuredPlaneInput(
                        id: plane.identifier,
                        center: SIMD3<Float>(c4.x, c4.y, c4.z),
                        normal: norm,
                        extent: SIMD2<Float>(plane.planeExtent.width, plane.planeExtent.height),
                        classification: clsRaw,
                        transform: plane.transform
                    )
                )
            }
        }

        if !newPlanes.isEmpty {
            bridge.lock.lock()
            for p in newPlanes { bridge.latestPlanes[p.id] = p }
            bridge.lock.unlock()
        }

        let meshAnchors = anchors.compactMap { $0 as? ARMeshAnchor }
        if !meshAnchors.isEmpty {
            Task { @MainActor [weak self] in
                self?.updateBlueprintMeshNodes(for: meshAnchors)
            }
        }
    }

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let cam = frame.camera
        let camT = cam.transform

        // 1. Always keep pins, locked shapes & live target projected smoothly to actual 2D portrait viewport
        bridge.lock.lock()
        let vpSize = bridge.viewportSize
        let uiOrient = bridge.interfaceOrientation
        let pinsToProject = bridge.pinnedIDsAndPositions
        let lockedToProject = bridge.lockedSnapshots
        let targetCornersToProject = bridge.latestTargetWorldCorners
        let sceneFeatureCornersToProject = bridge.latestSceneFeatureCorners
        let frozen = bridge.isFrozen
        let shouldAnalyze = !frozen && (frame.timestamp - bridge.lastAnalyzeTimestamp) >= 0.065
        if shouldAnalyze {
            bridge.lastAnalyzeTimestamp = frame.timestamp
        }
        let planes = Array(bridge.latestPlanes.values)
        bridge.lock.unlock()

        let invW = Float(1.0 / max(1.0, vpSize.width))
        let invH = Float(1.0 / max(1.0, vpSize.height))

        var projectedPins: [UUID: SIMD2<Float>] = [:]
        for item in pinsToProject {
            let p = cam.projectPoint(item.worldPos, orientation: uiOrient, viewportSize: vpSize)
            if p.x.isFinite && p.y.isFinite {
                projectedPins[item.id] = SIMD2<Float>(Float(p.x) * invW, Float(p.y) * invH)
            }
        }

        var projectedLocked: [UUID: [SIMD2<Float>]] = [:]
        for item in lockedToProject {
            let corners = item.measurement.worldCorners
            guard corners.count == 4 else { continue }
            projectedLocked[item.id] = corners.map { wp in
                let sp = cam.projectPoint(wp, orientation: uiOrient, viewportSize: vpSize)
                return SIMD2<Float>(Float(sp.x) * invW, Float(sp.y) * invH)
            }
        }

        let projectedTargetCorners: [SIMD2<Float>]? = (targetCornersToProject.count == 4)
            ? targetCornersToProject.map { wp in
                let sp = cam.projectPoint(wp, orientation: uiOrient, viewportSize: vpSize)
                return SIMD2<Float>(Float(sp.x) * invW, Float(sp.y) * invH)
            }
            : nil

        let projectedSceneFeatures: [[SIMD2<Float>]] = sceneFeatureCornersToProject.map { corners in
            guard corners.count == 4 else { return [] }
            return corners.map { wp in
                let sp = cam.projectPoint(wp, orientation: uiOrient, viewportSize: vpSize)
                return SIMD2<Float>(Float(sp.x) * invW, Float(sp.y) * invH)
            }
        }

        let pinsSnapshot = projectedPins
        let lockedSnapshot = projectedLocked
        let targetCornersSnapshot = projectedTargetCorners
        let sceneFeaturesSnapshot = projectedSceneFeatures

        guard shouldAnalyze else {
            if !pinsSnapshot.isEmpty || !lockedSnapshot.isEmpty || targetCornersSnapshot != nil || !sceneFeaturesSnapshot.isEmpty {
                Task { @MainActor [weak self] in
                    self?.applyProjectedPins(
                        pinsSnapshot,
                        projectedLocked: lockedSnapshot,
                        projectedTargetCorners: targetCornersSnapshot,
                        projectedSceneFeatures: sceneFeaturesSnapshot
                    )
                }
            }
            return
        }

        let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth
        let grid: [Float] = depthData.map {
            extractPortraitDepthGrid(
                from: $0.depthMap,
                confidenceBuffer: $0.confidenceMap
            )
        } ?? []

        let res = cam.imageResolution
        let intr = cam.intrinsics
        let fxNorm = res.width > 0 ? Float(intr.columns.0.x) / Float(res.width) : 0.78
        let fyNorm = res.height > 0 ? Float(intr.columns.1.y) / Float(res.height) : 1.04
        let cxNorm = res.width > 0 ? Float(intr.columns.2.x) / Float(res.width) : 0.5
        let cyNorm = res.height > 0 ? Float(intr.columns.2.y) / Float(res.height) : 0.5

        // Center distance & world position under laser reticle (LiDAR grid when available)
        let midIdx = (gridHeight / 2) * gridWidth + (gridWidth / 2)
        let centerDist = (!grid.isEmpty && midIdx < grid.count && grid[midIdx] > 0.14) ? grid[midIdx] : nil
        let centerWorld = centerDist.map {
            LiveMeasurementAnalyzer.unprojectDepthPixel(
                gx: gridWidth / 2,
                gy: gridHeight / 2,
                width: gridWidth,
                height: gridHeight,
                depthMeters: $0,
                fxNorm: fxNorm,
                fyNorm: fyNorm,
                cxNorm: cxNorm,
                cyNorm: cyNorm,
                cameraTransform: camT
            )
        }

        // Depth-edge target (LiDAR only)
        var target: LiveTargetMeasurement? = grid.isEmpty ? nil : LiveMeasurementAnalyzer.analyzeCrosshairDepth(
            depths: grid,
            width: gridWidth,
            height: gridHeight,
            fxNorm: fxNorm,
            fyNorm: fyNorm,
            cxNorm: cxNorm,
            cyNorm: cyNorm,
            cameraTransform: camT
        )

        // Fuse with ARKit classified plane hit (works on ALL iPhones, LiDAR and standard ARKit)
        if target?.kind != .doorway,
           let planeHit = raycastPlaneHit(planes: planes, cameraTransform: camT, cam: cam, vpSize: vpSize, orientation: uiOrient) {
            target = planeHit
        }

        // Project depth-based target worldCorners through ARCamera with actual viewportSize
        if var t = target, t.worldCorners.count == 4 {
            t.cornerScreenPoints = t.worldCorners.map { wp in
                let sp = cam.projectPoint(wp, orientation: uiOrient, viewportSize: vpSize)
                return SIMD2<Float>(Float(sp.x) * invW, Float(sp.y) * invH)
            }
            target = t
        }

        // Stairs (planes first, then vertical depth column if LiDAR present)
        let stairs = LiveMeasurementAnalyzer.detectStairsFromPlanes(planes, cameraTransform: camT)
            ?? (grid.isEmpty ? nil : LiveMeasurementAnalyzer.detectStairsFromDepthColumn(
                depths: grid,
                width: gridWidth,
                height: gridHeight,
                fxNorm: fxNorm,
                fyNorm: fyNorm,
                cxNorm: cxNorm,
                cyNorm: cyNorm,
                cameraTransform: camT
            ))

        // Wall corner / slope angle
        let corner = LiveMeasurementAnalyzer.detectCornerAngle(planes: planes, cameraTransform: camT)

        // Multi-feature simultaneous scene scan from visible ARKit planes (up to 5 features)
        let extraFeatures = collectVisibleSceneFeatures(
            planes: planes,
            primaryTarget: target,
            cameraTransform: camT,
            cam: cam,
            vpSize: vpSize,
            orientation: uiOrient
        )

        bridge.lock.lock()
        bridge.latestDepthGrid = grid
        bridge.latestCameraTransform = camT
        bridge.latestIntrinsics = (fxNorm, fyNorm, cxNorm, cyNorm)
        bridge.latestCrosshairWorld = centerWorld ?? target?.worldCenter
        bridge.latestCrosshairDist = centerDist ?? target?.distanceMeters
        bridge.latestCrosshairAngle = target?.surfaceAngleDeg

        if var newTarget = target, let prev = bridge.smoothedTarget, prev.kind == newTarget.kind {
            let a: Float = 0.16
            newTarget.widthMeters = prev.widthMeters * (1 - a) + newTarget.widthMeters * a
            newTarget.heightMeters = prev.heightMeters * (1 - a) + newTarget.heightMeters * a
            newTarget.areaSqMeters = newTarget.widthMeters * newTarget.heightMeters
            newTarget.distanceMeters = prev.distanceMeters * (1 - a) + newTarget.distanceMeters * a
            newTarget.surfaceAngleDeg = prev.surfaceAngleDeg * (1 - a) + newTarget.surfaceAngleDeg * a
            if let nt = newTarget.thicknessMeters, let pt = prev.thicknessMeters {
                newTarget.thicknessMeters = pt * (1 - a) + nt * a
            } else {
                newTarget.thicknessMeters = newTarget.thicknessMeters ?? prev.thicknessMeters
            }
            bridge.smoothedTarget = newTarget
            bridge.targetLastSeenTimestamp = frame.timestamp
            target = newTarget
        } else if let fresh = target {
            bridge.smoothedTarget = fresh
            bridge.targetLastSeenTimestamp = frame.timestamp
        } else if let held = bridge.smoothedTarget, (frame.timestamp - bridge.targetLastSeenTimestamp) < 0.55 {
            var reprojected = held
            if held.worldCorners.count == 4 {
                reprojected.cornerScreenPoints = held.worldCorners.map { wp in
                    let sp = cam.projectPoint(wp, orientation: uiOrient, viewportSize: vpSize)
                    return SIMD2<Float>(Float(sp.x) * invW, Float(sp.y) * invH)
                }
            }
            target = reprojected
        } else {
            bridge.smoothedTarget = nil
        }
        bridge.latestTargetWorldCorners = target?.worldCorners ?? []
        bridge.latestSceneFeatureCorners = extraFeatures.map(\.worldCorners)
        bridge.lock.unlock()

        let finalDist = centerDist ?? target?.distanceMeters
        let finalAngle = target?.surfaceAngleDeg
        let finalTarget = target
        let statusText: String = {
            if let stairs {
                return "Staircase · \(stairs.stepCount) steps"
            }
            if let t = finalTarget {
                let sq = t.isSquare90 ? " · 90° SQUARE" : ""
                let multi = extraFeatures.isEmpty ? "" : " · +\(extraFeatures.count) IN VIEW"
                return "\(t.label)\(sq)\(multi)"
            }
            return "Aim at a doorway, wall, stairs, or surface"
        }()

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.crosshairDistanceMeters = finalDist
            self.crosshairSurfaceAngleDeg = finalAngle
            self.targetMeasurement = finalTarget
            self.sceneFeatures = extraFeatures
            self.stairMeasurement = stairs
            self.cornerAngle = corner
            self.trackingMessage = statusText
            self.applyProjectedPins(pinsSnapshot, projectedLocked: lockedSnapshot)
        }
    }

    private func applyProjectedPins(
        _ projectedPins: [UUID: SIMD2<Float>],
        projectedLocked: [UUID: [SIMD2<Float>]] = [:],
        projectedTargetCorners: [SIMD2<Float>]? = nil,
        projectedSceneFeatures: [[SIMD2<Float>]] = []
    ) {
        if !projectedPins.isEmpty && !pinnedPoints.isEmpty {
            for idx in 0..<pinnedPoints.count {
                if let pt = projectedPins[pinnedPoints[idx].id] {
                    pinnedPoints[idx].screenPosition = pt
                }
            }
            pinnedSummary = LiveMeasurementAnalyzer.computePinnedSummary(
                points: pinnedPoints,
                closePolygon: closePolygon
            )
        }
        if !projectedLocked.isEmpty && !lockedFeatures.isEmpty {
            for idx in 0..<lockedFeatures.count {
                if let corners = projectedLocked[lockedFeatures[idx].id] {
                    lockedFeatures[idx].projectedCorners = corners
                }
            }
        }
        if let tCorners = projectedTargetCorners, var current = targetMeasurement {
            current.cornerScreenPoints = tCorners
            targetMeasurement = current
        }
        if !projectedSceneFeatures.isEmpty && !sceneFeatures.isEmpty {
            let count = min(sceneFeatures.count, projectedSceneFeatures.count)
            for idx in 0..<count where projectedSceneFeatures[idx].count == 4 {
                sceneFeatures[idx].cornerScreenPoints = projectedSceneFeatures[idx]
            }
        }
    }

    nonisolated private func collectVisibleSceneFeatures(
        planes: [MeasuredPlaneInput],
        primaryTarget: LiveTargetMeasurement?,
        cameraTransform: simd_float4x4,
        cam: ARCamera,
        vpSize: CGSize,
        orientation: UIInterfaceOrientation
    ) -> [LiveTargetMeasurement] {
        let camPos = SIMD3<Float>(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
        let camForward = -SIMD3<Float>(cameraTransform.columns.2.x, cameraTransform.columns.2.y, cameraTransform.columns.2.z)

        var candidates: [(dist: Float, feature: LiveTargetMeasurement)] = []
        for p in planes {
            let delta = p.center - camPos
            let dist = simd_length(delta)
            guard dist > 0.35 && dist < 5.2 else { continue }
            guard simd_dot(delta / dist, camForward) > 0.20 else { continue }
            guard p.extent.x >= 0.20 && p.extent.y >= 0.20 else { continue }

            // Skip plane if basically coincident with primary target
            if let pt = primaryTarget, simd_length(p.center - pt.worldCenter) < 0.45 {
                continue
            }

            let feat = buildPlaneMeasurement(plane: p, distance: dist, cam: cam, vpSize: vpSize, orientation: orientation)
            if feat.cornerScreenPoints.contains(where: { $0.x >= 0.02 && $0.x <= 0.98 && $0.y >= 0.05 && $0.y <= 0.92 }) {
                candidates.append((dist, feat))
            }
        }
        candidates.sort { $0.dist < $1.dist }
        return candidates.prefix(5).map(\.feature)
    }

    nonisolated private func raycastPlaneHit(
        planes: [MeasuredPlaneInput],
        cameraTransform: simd_float4x4,
        cam: ARCamera,
        vpSize: CGSize,
        orientation: UIInterfaceOrientation
    ) -> LiveTargetMeasurement? {
        let camPos = SIMD3<Float>(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
        let camForward = -SIMD3<Float>(cameraTransform.columns.2.x, cameraTransform.columns.2.y, cameraTransform.columns.2.z)

        var bestT: Float = 6.0
        var bestPlane: MeasuredPlaneInput?

        for p in planes {
            let denom = simd_dot(camForward, p.normal)
            guard abs(denom) > 0.12 else { continue }
            let t = simd_dot(p.center - camPos, p.normal) / denom
            guard t > 0.25 && t < bestT else { continue }

            let hitWorld = camPos + camForward * t
            let localHit = p.transform.inverse * SIMD4<Float>(hitWorld.x, hitWorld.y, hitWorld.z, 1.0)
            let halfW = max(0.12, p.extent.x * 0.55)
            let halfH = max(0.12, p.extent.y * 0.55)
            guard abs(localHit.x) <= halfW && abs(localHit.z) <= halfH else { continue }

            bestT = t
            bestPlane = p
        }

        guard let plane = bestPlane else { return nil }
        return buildPlaneMeasurement(plane: plane, distance: bestT, cam: cam, vpSize: vpSize, orientation: orientation)
    }

    nonisolated private func buildPlaneMeasurement(
        plane: MeasuredPlaneInput,
        distance: Float,
        cam: ARCamera,
        vpSize: CGSize,
        orientation: UIInterfaceOrientation
    ) -> LiveTargetMeasurement {
        let kind: LiveTargetKind
        let label: String
        switch plane.classification {
        case MeshSemanticClass.door.rawValue:
            kind = .door; label = "Door Panel"
        case MeshSemanticClass.window.rawValue:
            kind = .window; label = "Window Frame"
        case MeshSemanticClass.wall.rawValue:
            kind = .wall; label = "Wall Surface"
        case MeshSemanticClass.table.rawValue, MeshSemanticClass.seat.rawValue:
            kind = .table; label = "Flat Surface"
        default:
            kind = .surface; label = "Architectural Plane"
        }

        // Compute world width (horizontal) & height cleanly from plane local X & Z axes
        let axisX = SIMD3<Float>(plane.transform.columns.0.x, plane.transform.columns.0.y, plane.transform.columns.0.z)
        let axisZ = SIMD3<Float>(plane.transform.columns.2.x, plane.transform.columns.2.y, plane.transform.columns.2.z)
        let w = plane.extent.x
        let h = plane.extent.y

        // Orient width horizontally and height vertically when vertical surface
        let widthM: Float
        let heightM: Float
        if abs(axisZ.y) > abs(axisX.y) {
            widthM = w; heightM = h
        } else {
            widthM = h; heightM = w
        }

        let hw = plane.extent.x * 0.5
        let hh = plane.extent.y * 0.5
        let cWorlds = [
            plane.center - axisX * hw - axisZ * hh,
            plane.center + axisX * hw - axisZ * hh,
            plane.center + axisX * hw + axisZ * hh,
            plane.center - axisX * hw + axisZ * hh
        ]
        let invW = Float(1.0 / max(1.0, vpSize.width))
        let invH = Float(1.0 / max(1.0, vpSize.height))
        let corners2D: [SIMD2<Float>] = cWorlds.map { wp in
            let sp = cam.projectPoint(wp, orientation: orientation, viewportSize: vpSize)
            return SIMD2<Float>(Float(sp.x) * invW, Float(sp.y) * invH)
        }
        let tiltDeg = acosf(min(1.0, abs(plane.normal.y))) * (180.0 / Float.pi)
        let quadMetrics = LiveMeasurementAnalyzer.computeQuadMetrics(cWorlds)

        return LiveTargetMeasurement(
            kind: kind,
            label: label,
            widthMeters: widthM,
            heightMeters: heightM,
            thicknessMeters: nil,
            areaSqMeters: widthM * heightM,
            distanceMeters: distance,
            surfaceAngleDeg: tiltDeg,
            confidence: 0.90,
            cornerAnglesDeg: quadMetrics.cornerAngles,
            edgeLengthsMeters: quadMetrics.edgeLengths,
            cornerScreenPoints: corners2D,
            worldCenter: plane.center,
            worldCorners: cWorlds
        )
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
            let sy = (Float(gy) + 0.5) / Float(gridHeight)
            let sxCol = min(srcW - 1, max(0, Int(sy * Float(srcW))))
            for gx in 0..<gridWidth {
                let sx = (Float(gx) + 0.5) / Float(gridWidth)
                let syRow = min(srcH - 1, max(0, Int((1.0 - sx) * Float(srcH))))

                if let confPtr, confPtr[syRow * confRowBytes + sxCol] == 0 {
                    grid[gy * gridWidth + gx] = 0
                    continue
                }
                let d = ptr[syRow * rowFloats + sxCol]
                grid[gy * gridWidth + gx] = (d.isFinite && d > 0.12 && d < 6.0) ? d : 0
            }
        }
        return grid
    }
}
