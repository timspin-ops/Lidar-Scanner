import ARKit
import Combine
import CoreImage
import Foundation
import SceneKit
import UIKit
import Vision
import simd

struct LiveWallCluster: Sendable {
    let id: UUID
    var label: String
    var normal2D: SIMD2<Float>
    var tangent2D: SIMD2<Float>
    var offsetSum: Float
    var weightSum: Float
    var tMin: Float
    var tMax: Float

    var averageOffset: Float {
        offsetSum / max(1e-4, weightSum)
    }

    func toSegment(roomName: String) -> CatalogWallSegment {
        let off = averageOffset
        let start = normal2D * off + tangent2D * tMin
        let end = normal2D * off + tangent2D * tMax
        return CatalogWallSegment(
            id: id,
            label: label,
            roomName: roomName,
            start2D: start,
            end2D: end,
            normal2D: normal2D
        )
    }
}

struct CapturedWalkEntry: Identifiable {
    let id: UUID
    var item: CatalogArtworkItem
    var worldCenter: SIMD3<Float>
    var image: UIImage
}

struct LiveCatalogBox: Identifiable {
    let id = UUID()
    let corners: [SIMD2<Float>]
    let label: String
    let isCaptured: Bool
}

private final class CatalogScanBridge: @unchecked Sendable {
    let lock = NSLock()
    var isVisionBusy = false
    var forceCaptureRequested = false
    var pendingTapMarkNorm: SIMD2<Float>? = nil
    var lastAnalyzeTimestamp: TimeInterval = 0
    var minArtSizeMeters: Float = 0.1524
    var unit: ArtMeasurementUnit = .inches
    var roomName: String = "Main Room"
    var viewportSize = CGSize(width: 390, height: 844)
    var interfaceOrientation: UIInterfaceOrientation = .portrait
    var latestPlanes: [UUID: MeasuredPlaneInput] = [:]
    var latestFeaturePoints: [SIMD3<Float>] = []
    var wallClusters: [LiveWallCluster] = []
    var capturedItems: [(id: UUID, worldCenter: SIMD3<Float>, quality: Float)] = []
}

private struct CatalogVisionPacket: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let camera: ARCamera
    let depthGrid: [Float]
    let featurePoints: [SIMD3<Float>]
    let planes: [MeasuredPlaneInput]
    let intrinsics: (fx: Float, fy: Float, cx: Float, cy: Float)
    let cameraTransform: simd_float4x4
    let timestamp: TimeInterval
    let viewportSize: CGSize
    let interfaceOrientation: UIInterfaceOrientation
    let minDimensionMeters: Float
    let unit: ArtMeasurementUnit
    let roomName: String
    let tapMarkNorm: SIMD2<Float>?
    let forceCapture: Bool
}

@MainActor
final class ArtCatalogScanManager: NSObject, ObservableObject, ARSessionDelegate {
    @Published var roomName: String = "Main Room" {
        didSet {
            bridge.lock.lock()
            bridge.roomName = roomName
            bridge.lock.unlock()
        }
    }
    @Published var unit: ArtMeasurementUnit = .inches {
        didSet {
            bridge.lock.lock()
            bridge.unit = unit
            bridge.lock.unlock()
        }
    }
    @Published private(set) var isPaused: Bool = false
    @Published private(set) var hasStartedSession: Bool = false
    @Published private(set) var isLiDARActive: Bool = false
    @Published private(set) var capturedEntries: [CapturedWalkEntry] = []
    @Published private(set) var wallSegments: [CatalogWallSegment] = []
    @Published private(set) var liveBoxes: [LiveCatalogBox] = []
    @Published private(set) var statusBanner: String?

    let arSession = ARSession()
    nonisolated private let bridge = CatalogScanBridge()
    nonisolated private let visionQueue = DispatchQueue(label: "com.timspinops.wallwright.catalogvision", qos: .userInitiated)
    nonisolated private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    nonisolated private let gridWidth = 48
    nonisolated private let gridHeight = 36

    override init() {
        super.init()
        let savedMin = UserDefaults.standard.double(forKey: "Wallwright.minArtSizeInches")
        let minIn = savedMin >= 4.0 ? Float(min(36.0, savedMin)) : 6.0
        bridge.minArtSizeMeters = minIn * 0.0254
        arSession.delegate = self
    }

    private func buildARConfiguration() -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.vertical, .horizontal]
        // Automatically engage LiDAR when supported; seamlessly fall back to ARKit planes + feature points
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            config.frameSemantics.insert(.smoothedSceneDepth)
            isLiDARActive = true
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
            isLiDARActive = true
        } else {
            isLiDARActive = false
        }
        return config
    }

    func start() {
        UIApplication.shared.isIdleTimerDisabled = true
        #if !targetEnvironment(simulator)
        guard ARWorldTrackingConfiguration.isSupported else { return }
        let config = buildARConfiguration()
        if hasStartedSession {
            arSession.run(config) // Resume seamlessly without wiping anchors
        } else {
            arSession.run(config, options: [.resetTracking, .removeExistingAnchors])
            hasStartedSession = true
        }
        isPaused = false
        #else
        if !hasStartedSession {
            seedSimulatorWalkPreview()
            hasStartedSession = true
        }
        isPaused = false
        #endif
    }

    func pauseScan() {
        UIApplication.shared.isIdleTimerDisabled = false
        arSession.pause()
        isPaused = true
        liveBoxes = []
        showToast("Scan paused — tap Resume to continue")
    }

    func resumeScan() {
        UIApplication.shared.isIdleTimerDisabled = true
        #if !targetEnvironment(simulator)
        guard ARWorldTrackingConfiguration.isSupported else { return }
        let config = buildARConfiguration()
        arSession.run(config) // Keep tracked walls & world alignment intact
        #endif
        isPaused = false
        showToast("Resumed scanning \(roomName)")
    }

    func stop() {
        UIApplication.shared.isIdleTimerDisabled = false
        arSession.pause()
        isPaused = true
    }

    func seedExistingWalls(_ existingWalls: [CatalogWallSegment], forRoom room: String) {
        let roomWalls = existingWalls.filter { $0.roomName == room }
        guard !roomWalls.isEmpty else { return }
        bridge.lock.lock()
        if bridge.wallClusters.isEmpty {
            bridge.wallClusters = roomWalls.map { w in
                let d = w.end2D - w.start2D
                let len = max(0.35, simd_length(d))
                let tan2 = d / len
                let n2 = simd_length(w.normal2D) > 1e-4 ? simd_normalize(w.normal2D) : SIMD2<Float>(-tan2.y, tan2.x)
                let t0 = simd_dot(w.start2D, tan2)
                let t1 = simd_dot(w.end2D, tan2)
                let off = simd_dot(w.center2D, n2)
                return LiveWallCluster(
                    id: w.id,
                    label: w.label,
                    normal2D: n2,
                    tangent2D: tan2,
                    offsetSum: off * len,
                    weightSum: len,
                    tMin: min(t0, t1),
                    tMax: max(t0, t1)
                )
            }
            wallSegments = bridge.wallClusters.map { $0.toSegment(roomName: room) }
        }
        bridge.lock.unlock()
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

    func markArtwork(at normalizedPoint: SIMD2<Float>) {
        if isPaused {
            resumeScan()
        }
        bridge.lock.lock()
        bridge.pendingTapMarkNorm = normalizedPoint
        bridge.lock.unlock()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func captureBestVisibleNow() {
        if isPaused {
            resumeScan()
        }
        bridge.lock.lock()
        bridge.forceCaptureRequested = true
        bridge.lock.unlock()
        showToast("Marking artwork...")
    }

    func updateSessionEntry(_ updated: CatalogArtworkItem) {
        guard let idx = capturedEntries.firstIndex(where: { $0.id == updated.id }) else { return }
        capturedEntries[idx].item = updated
    }

    func removeSessionCapture(_ id: UUID) {
        capturedEntries.removeAll { $0.id == id }
        bridge.lock.lock()
        bridge.capturedItems.removeAll { $0.id == id }
        bridge.lock.unlock()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    @discardableResult
    func commitSessionToStore(_ store: ArtCatalogStore) -> Int {
        guard !capturedEntries.isEmpty else { return 0 }
        let items = capturedEntries.map(\.item)
        var images: [UUID: UIImage] = [:]
        for entry in capturedEntries {
            images[entry.id] = entry.image
        }
        let cleanRoom = roomName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalRoom = cleanRoom.isEmpty ? "Gallery" : cleanRoom
        let finalWalls = wallSegments.map {
            CatalogWallSegment(
                id: $0.id,
                label: $0.label,
                roomName: finalRoom,
                start2D: $0.start2D,
                end2D: $0.end2D,
                normal2D: $0.normal2D
            )
        }
        let finalItems = items.map { item -> CatalogArtworkItem in
            var copy = item
            copy.roomName = finalRoom
            return copy
        }
        _ = store.mergeSession(items: finalItems, images: images, walls: finalWalls)
        return finalItems.count
    }

    // MARK: - Wall Clustering & Quality Scoring

    nonisolated static func wallLabel(forIndex index: Int) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        if index < letters.count {
            return "Wall \(letters[index])"
        }
        return "Wall \(index + 1)"
    }

    @discardableResult
    nonisolated static func upsertWallCluster(
        clusters: inout [LiveWallCluster],
        center: SIMD3<Float>,
        normal: SIMD3<Float>,
        halfWidth: Float
    ) -> String {
        var n2 = SIMD2<Float>(normal.x, normal.z)
        let nLen = simd_length(n2)
        if nLen < 1e-4 {
            n2 = SIMD2<Float>(0, 1)
        } else {
            n2 /= nLen
        }
        let tan2 = SIMD2<Float>(-n2.y, n2.x)
        let c2 = SIMD2<Float>(center.x, center.z)
        let segLen = max(0.35, halfWidth * 2.0)

        for idx in 0..<clusters.count {
            let dot = simd_dot(clusters[idx].normal2D, n2)
            guard dot > 0.88 else { continue }
            let offsetDiff = abs(clusters[idx].averageOffset - simd_dot(c2, clusters[idx].normal2D))
            guard offsetDiff < 0.40 else { continue }

            let tProj = simd_dot(c2, clusters[idx].tangent2D)
            let half = segLen * 0.5
            if (tProj + half) >= (clusters[idx].tMin - 2.2) && (tProj - half) <= (clusters[idx].tMax + 2.2) {
                clusters[idx].offsetSum += simd_dot(c2, clusters[idx].normal2D) * segLen
                clusters[idx].weightSum += segLen
                clusters[idx].tMin = min(clusters[idx].tMin, tProj - half)
                clusters[idx].tMax = max(clusters[idx].tMax, tProj + half)
                return clusters[idx].label
            }
        }

        let newLabel = wallLabel(forIndex: clusters.count)
        let tCenter = simd_dot(c2, tan2)
        let off = simd_dot(c2, n2)
        let half = segLen * 0.5
        clusters.append(
            LiveWallCluster(
                id: UUID(),
                label: newLabel,
                normal2D: n2,
                tangent2D: tan2,
                offsetSum: off * segLen,
                weightSum: segLen,
                tMin: tCenter - half,
                tMax: tCenter + half
            )
        )
        return newLabel
    }

    nonisolated static func computeCaptureQuality(
        wallNormal: SIMD3<Float>,
        camForward: SIMD3<Float>,
        distance: Float,
        screenCornersPortrait: [SIMD2<Float>],
        confidence: Float
    ) -> Float {
        let facing = max(0.0, min(1.0, simd_dot(-simd_normalize(camForward), simd_normalize(wallNormal))))

        var marginScore: Float = 1.0
        for pt in screenCornersPortrait {
            let minEdge = min(min(pt.x, 1.0 - pt.x), min(pt.y, 1.0 - pt.y))
            if minEdge < 0.04 {
                marginScore = min(marginScore, max(0.0, minEdge / 0.04))
            }
        }

        let distScore: Float
        if distance >= 0.75 && distance <= 2.6 {
            distScore = 1.0
        } else if distance < 0.75 {
            distScore = max(0.2, distance / 0.75)
        } else {
            distScore = max(0.2, 1.0 - (distance - 2.6) / 3.0)
        }

        let confScore = max(0.0, min(1.0, confidence))
        return 0.45 * facing + 0.25 * marginScore + 0.15 * distScore + 0.15 * confScore
    }

    // MARK: - High-Resolution Perspective Cropping

    nonisolated private func cropPerspectiveArtwork(
        from pixelBuffer: CVPixelBuffer,
        observation: VNRectangleObservation
    ) -> UIImage? {
        let baseCI = CIImage(cvPixelBuffer: pixelBuffer).oriented(.right)
        let extent = baseCI.extent
        guard extent.width > 64, extent.height > 64 else { return nil }

        // Inset corners slightly toward center (0.8%) to exclude surrounding wall edge
        let cx = (observation.topLeft.x + observation.topRight.x + observation.bottomRight.x + observation.bottomLeft.x) * 0.25
        let cy = (observation.topLeft.y + observation.topRight.y + observation.bottomRight.y + observation.bottomLeft.y) * 0.25
        func toCIPoint(_ pt: CGPoint) -> CIVector {
            let tx = cx + (pt.x - cx) * 0.992
            let ty = cy + (pt.y - cy) * 0.992
            let px = max(extent.minX, min(extent.maxX, extent.origin.x + tx * extent.width))
            let py = max(extent.minY, min(extent.maxY, extent.origin.y + ty * extent.height))
            return CIVector(x: px, y: py)
        }

        guard let filter = CIFilter(name: "CIPerspectiveCorrection") else { return nil }
        filter.setValue(baseCI, forKey: kCIInputImageKey)
        filter.setValue(toCIPoint(observation.topLeft), forKey: "inputTopLeft")
        filter.setValue(toCIPoint(observation.topRight), forKey: "inputTopRight")
        filter.setValue(toCIPoint(observation.bottomRight), forKey: "inputBottomRight")
        filter.setValue(toCIPoint(observation.bottomLeft), forKey: "inputBottomLeft")

        guard let output = filter.outputImage else { return nil }
        let outExtent = output.extent.intersection(CGRect(origin: output.extent.origin, size: CGSize(width: 4096, height: 4096)))
        guard outExtent.width >= 60, outExtent.height >= 60,
              let cgImage = ciContext.createCGImage(output, from: outExtent) else {
            return nil
        }
        return UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
    }

    nonisolated private func cropFallbackRegion(
        from pixelBuffer: CVPixelBuffer,
        portraitCenterTopLeft: SIMD2<Float>
    ) -> UIImage? {
        let baseCI = CIImage(cvPixelBuffer: pixelBuffer).oriented(.right)
        let extent = baseCI.extent
        guard extent.width > 120, extent.height > 120 else { return nil }

        let cropW = extent.width * 0.44
        let cropH = cropW * 1.25
        let cx = extent.origin.x + CGFloat(portraitCenterTopLeft.x) * extent.width
        let cy = extent.origin.y + CGFloat(1.0 - portraitCenterTopLeft.y) * extent.height
        let rect = CGRect(x: cx - cropW * 0.5, y: cy - cropH * 0.5, width: cropW, height: cropH).intersection(extent)
        guard rect.width >= 80, rect.height >= 80,
              let cgImage = ciContext.createCGImage(baseCI, from: rect) else {
            return nil
        }
        return UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
    }

    // MARK: - ARSessionDelegate

    nonisolated func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        handleAnchors(anchors)
    }

    nonisolated func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        handleAnchors(anchors)
    }

    nonisolated private func handleAnchors(_ anchors: [ARAnchor]) {
        var updates: [MeasuredPlaneInput] = []
        for a in anchors {
            if let plane = a as? ARPlaneAnchor {
                let c4 = plane.transform * SIMD4<Float>(plane.center.x, plane.center.y, plane.center.z, 1.0)
                let norm = simd_normalize(SIMD3<Float>(plane.transform.columns.1.x, plane.transform.columns.1.y, plane.transform.columns.1.z))
                let cls: UInt8 = abs(norm.y) < 0.40 ? MeshSemanticClass.wall.rawValue : MeshSemanticClass.none.rawValue
                updates.append(
                    MeasuredPlaneInput(
                        id: plane.identifier,
                        center: SIMD3<Float>(c4.x, c4.y, c4.z),
                        normal: norm,
                        extent: SIMD2<Float>(plane.planeExtent.width, plane.planeExtent.height),
                        classification: cls,
                        transform: plane.transform
                    )
                )
            }
        }
        guard !updates.isEmpty else { return }

        bridge.lock.lock()
        for u in updates {
            bridge.latestPlanes[u.id] = u
            if abs(u.normal.y) < 0.40 && max(u.extent.x, u.extent.y) >= 0.45 {
                _ = Self.upsertWallCluster(
                    clusters: &bridge.wallClusters,
                    center: u.center,
                    normal: u.normal,
                    halfWidth: max(0.3, u.extent.x * 0.5)
                )
            }
        }
        let rName = bridge.roomName
        let segments = bridge.wallClusters.map { $0.toSegment(roomName: rName) }
        bridge.lock.unlock()

        Task { @MainActor [weak self] in
            self?.wallSegments = segments
        }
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
        let sampledFeatures: [SIMD3<Float>] = frame.rawFeaturePoints.map { Array($0.points.prefix(350)) } ?? []

        bridge.lock.lock()
        let force = bridge.forceCaptureRequested
        let tapNorm = bridge.pendingTapMarkNorm
        let hasUserTrigger = force || (tapNorm != nil)
        let shouldRun = !bridge.isVisionBusy && (hasUserTrigger || (frame.timestamp - bridge.lastAnalyzeTimestamp) >= 0.20)
        guard shouldRun else {
            bridge.lock.unlock()
            return
        }
        bridge.isVisionBusy = true
        bridge.forceCaptureRequested = false
        bridge.pendingTapMarkNorm = nil
        bridge.lastAnalyzeTimestamp = frame.timestamp
        if !sampledFeatures.isEmpty {
            bridge.latestFeaturePoints = sampledFeatures
        }
        let featureSnap = bridge.latestFeaturePoints
        let planes = Array(bridge.latestPlanes.values)
        let vpSize = bridge.viewportSize
        let uiOrient = bridge.interfaceOrientation
        let minDim = bridge.minArtSizeMeters
        let curUnit = bridge.unit
        let rName = bridge.roomName
        bridge.lock.unlock()

        let depthGrid: [Float]
        if let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth {
            depthGrid = extractPortraitDepthGrid(from: depthData.depthMap)
        } else {
            depthGrid = []
        }

        let packet = CatalogVisionPacket(
            pixelBuffer: frame.capturedImage,
            camera: cam,
            depthGrid: depthGrid,
            featurePoints: featureSnap,
            planes: planes,
            intrinsics: (fxNorm, fyNorm, cxNorm, cyNorm),
            cameraTransform: camT,
            timestamp: frame.timestamp,
            viewportSize: vpSize,
            interfaceOrientation: uiOrient,
            minDimensionMeters: minDim,
            unit: curUnit,
            roomName: rName,
            tapMarkNorm: tapNorm,
            forceCapture: force
        )

        visionQueue.async { [weak self] in
            self?.runCatalogVision(packet: packet)
        }
    }

    nonisolated private func runCatalogVision(packet: CatalogVisionPacket) {
        defer {
            bridge.lock.lock()
            bridge.isVisionBusy = false
            bridge.lock.unlock()
        }

        let request = VNDetectRectanglesRequest()
        request.maximumObservations = 10
        request.minimumConfidence = 0.68
        request.minimumSize = 0.07
        request.minimumAspectRatio = 0.25
        request.quadratureTolerance = 18.0

        let handler = VNImageRequestHandler(cvPixelBuffer: packet.pixelBuffer, orientation: .right, options: [:])
        let observations: [VNRectangleObservation] = ((try? handler.perform([request])) != nil) ? (request.results ?? []) : []

        let camForward = -SIMD3<Float>(packet.cameraTransform.columns.2.x, packet.cameraTransform.columns.2.y, packet.cameraTransform.columns.2.z)

        struct Candidate {
            let obs: VNRectangleObservation
            let art: DetectedArtwork
            let screenCorners: [SIMD2<Float>]
            let quality: Float
            let wallLabel: String
            let existingID: UUID?
        }

        var candidates: [Candidate] = []
        var overlayBoxes: [LiveCatalogBox] = []
        var updatedSegmentsCache: [CatalogWallSegment]?

        for obs in observations {
            let vRect = VisionRectInput(
                topLeft: SIMD2<Float>(Float(obs.topLeft.x), Float(1.0 - obs.topLeft.y)),
                topRight: SIMD2<Float>(Float(obs.topRight.x), Float(1.0 - obs.topRight.y)),
                bottomRight: SIMD2<Float>(Float(obs.bottomRight.x), Float(1.0 - obs.bottomRight.y)),
                bottomLeft: SIMD2<Float>(Float(obs.bottomLeft.x), Float(1.0 - obs.bottomLeft.y)),
                confidence: obs.confidence
            )
            let measured = WallArtAnalyzer.measureVisionRectangles(
                rects: [vRect],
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
                minDimensionMeters: (packet.tapMarkNorm != nil) ? 0.06 : packet.minDimensionMeters,
                featurePoints: packet.featurePoints
            )
            guard let art = measured.first, art.worldCorners.count == 4 else { continue }

            let screenCorners = art.worldCorners.map { wp -> SIMD2<Float> in
                let sp = packet.camera.projectPoint(wp, orientation: packet.interfaceOrientation, viewportSize: packet.viewportSize)
                return SIMD2<Float>(
                    Float(sp.x / max(1, packet.viewportSize.width)),
                    Float(sp.y / max(1, packet.viewportSize.height))
                )
            }

            let quality = Self.computeCaptureQuality(
                wallNormal: art.worldNormal,
                camForward: camForward,
                distance: art.distanceMeters,
                screenCornersPortrait: [vRect.topLeft, vRect.topRight, vRect.bottomRight, vRect.bottomLeft],
                confidence: obs.confidence
            )

            bridge.lock.lock()
            let wallName = Self.upsertWallCluster(
                clusters: &bridge.wallClusters,
                center: art.worldCenter,
                normal: art.worldNormal,
                halfWidth: max(0.3, art.widthMeters * 0.6)
            )
            updatedSegmentsCache = bridge.wallClusters.map { $0.toSegment(roomName: packet.roomName) }
            let existingIdx = bridge.capturedItems.firstIndex { simd_length($0.worldCenter - art.worldCenter) < 0.28 }
            let existingID = existingIdx.map { bridge.capturedItems[$0].id }
            bridge.lock.unlock()

            candidates.append(
                Candidate(
                    obs: obs,
                    art: art,
                    screenCorners: screenCorners,
                    quality: quality,
                    wallLabel: wallName,
                    existingID: existingID
                )
            )

            overlayBoxes.append(
                LiveCatalogBox(
                    corners: screenCorners,
                    label: "\(wallName) · \(packet.unit.formatDimensions(width: art.widthMeters, height: art.heightMeters))",
                    isCaptured: existingID != nil
                )
            )
        }

        // Strict tap-to-mark: only save when the user taps an artwork (or explicitly presses Capture Now)
        if let tapNorm = packet.tapMarkNorm {
            let hit = candidates.first(where: { WallArtAnalyzer.pointInQuad(tapNorm, quad: $0.screenCorners) })
                ?? candidates.min(by: { a, b in
                    let ca = a.screenCorners.reduce(.zero, +) / 4.0
                    let cb = b.screenCorners.reduce(.zero, +) / 4.0
                    return simd_length(ca - tapNorm) < simd_length(cb - tapNorm)
                }).flatMap { cand -> Candidate? in
                    let c = cand.screenCorners.reduce(.zero, +) / 4.0
                    return simd_length(c - tapNorm) <= 0.18 ? cand : nil
                }

            if let picked = hit, let cropped = cropPerspectiveArtwork(from: packet.pixelBuffer, observation: picked.obs) {
                storeMarkedArtwork(
                    entryID: picked.existingID ?? UUID(),
                    worldCenter: picked.art.worldCenter,
                    widthMeters: picked.art.widthMeters,
                    heightMeters: picked.art.heightMeters,
                    wallLabel: picked.wallLabel,
                    quality: picked.quality,
                    image: cropped,
                    packet: packet,
                    segments: updatedSegmentsCache
                )
            } else {
                // Fallback direct crop around tap even if no crisp rectangle edges were found
                let portraitTap = WallArtAnalyzer.viewportToPortraitNormalized(tapNorm, orientation: packet.interfaceOrientation)
                if let cropped = cropFallbackRegion(from: packet.pixelBuffer, portraitCenterTopLeft: portraitTap) {
                    let camPos = SIMD3<Float>(packet.cameraTransform.columns.3.x, packet.cameraTransform.columns.3.y, packet.cameraTransform.columns.3.z)
                    let ray = WallArtAnalyzer.rayDirectionPortraitNormalized(
                        nx: portraitTap.x, ny: portraitTap.y,
                        fxNorm: packet.intrinsics.fx, fyNorm: packet.intrinsics.fy,
                        cxNorm: packet.intrinsics.cx, cyNorm: packet.intrinsics.cy,
                        cameraTransform: packet.cameraTransform
                    )
                    let estCenter = camPos + ray * 1.6
                    bridge.lock.lock()
                    let wallName = Self.upsertWallCluster(clusters: &bridge.wallClusters, center: estCenter, normal: -ray, halfWidth: 0.4)
                    let segs = bridge.wallClusters.map { $0.toSegment(roomName: packet.roomName) }
                    bridge.lock.unlock()

                    storeMarkedArtwork(
                        entryID: UUID(),
                        worldCenter: estCenter,
                        widthMeters: 0.4064,
                        heightMeters: 0.5080,
                        wallLabel: wallName,
                        quality: 0.72,
                        image: cropped,
                        packet: packet,
                        segments: segs
                    )
                }
            }
        } else if packet.forceCapture {
            if let best = candidates.filter({ $0.existingID == nil }).max(by: { $0.quality < $1.quality })
                ?? candidates.max(by: { $0.quality < $1.quality }),
               let cropped = cropPerspectiveArtwork(from: packet.pixelBuffer, observation: best.obs) {
                storeMarkedArtwork(
                    entryID: best.existingID ?? UUID(),
                    worldCenter: best.art.worldCenter,
                    widthMeters: best.art.widthMeters,
                    heightMeters: best.art.heightMeters,
                    wallLabel: best.wallLabel,
                    quality: best.quality,
                    image: cropped,
                    packet: packet,
                    segments: updatedSegmentsCache
                )
            }
        }

        let boxesCopy = overlayBoxes
        let segsCopy = updatedSegmentsCache
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.liveBoxes = boxesCopy
            if let segsCopy {
                self.wallSegments = segsCopy
            }
        }
    }

    nonisolated private func storeMarkedArtwork(
        entryID: UUID,
        worldCenter: SIMD3<Float>,
        widthMeters: Float,
        heightMeters: Float,
        wallLabel: String,
        quality: Float,
        image: UIImage,
        packet: CatalogVisionPacket,
        segments: [CatalogWallSegment]?
    ) {
        let pos2D = SIMD2<Float>(worldCenter.x, worldCenter.z)
        bridge.lock.lock()
        if let idx = bridge.capturedItems.firstIndex(where: { $0.id == entryID }) {
            bridge.capturedItems[idx] = (entryID, worldCenter, quality)
        } else {
            bridge.capturedItems.append((entryID, worldCenter, quality))
        }
        bridge.lock.unlock()

        Task { @MainActor [weak self] in
            guard let self else { return }
            if let segments {
                self.wallSegments = segments
            }
            if let idx = self.capturedEntries.firstIndex(where: { $0.id == entryID }) {
                self.capturedEntries[idx].image = image
                self.capturedEntries[idx].item.widthMeters = widthMeters
                self.capturedEntries[idx].item.heightMeters = heightMeters
                self.capturedEntries[idx].item.wallLabel = wallLabel
                self.capturedEntries[idx].item.captureQualityScore = quality
                self.capturedEntries[idx].item.scannedAt = Date()
                self.capturedEntries[idx].worldCenter = worldCenter
                self.showToast("Updated \(self.capturedEntries[idx].item.title) on \(wallLabel)")
            } else {
                let now = Date()
                let newItem = CatalogArtworkItem(
                    id: entryID,
                    title: "Artwork \(self.capturedEntries.count + 1)",
                    artist: "",
                    artworkDate: "",
                    notes: "",
                    roomName: packet.roomName,
                    wallLabel: wallLabel,
                    widthMeters: widthMeters,
                    heightMeters: heightMeters,
                    mapPosition2D: pos2D,
                    captureQualityScore: quality,
                    createdAt: now,
                    scannedAt: now,
                    source: "Walk Scan"
                )
                self.capturedEntries.insert(
                    CapturedWalkEntry(id: entryID, item: newItem, worldCenter: worldCenter, image: image),
                    at: 0
                )
                self.showToast("Marked on \(wallLabel) · \(packet.unit.formatDimensions(width: widthMeters, height: heightMeters))")
            }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
    }

    nonisolated private func extractPortraitDepthGrid(from depthBuffer: CVPixelBuffer) -> [Float] {
        CVPixelBufferLockBaseAddress(depthBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(depthBuffer) else { return [] }
        let srcW = CVPixelBufferGetWidth(depthBuffer)
        let srcH = CVPixelBufferGetHeight(depthBuffer)
        let rowFloats = CVPixelBufferGetBytesPerRow(depthBuffer) / MemoryLayout<Float>.stride
        let ptr = base.assumingMemoryBound(to: Float.self)

        var grid = [Float](repeating: 0, count: gridWidth * gridHeight)
        for gy in 0..<gridHeight {
            let sx = min(srcW - 1, max(0, Int((Float(gy) + 0.5) / Float(gridHeight) * Float(srcW))))
            for gx in 0..<gridWidth {
                let sy = min(srcH - 1, max(0, Int((1.0 - (Float(gx) + 0.5) / Float(gridWidth)) * Float(srcH))))
                let val = ptr[sy * rowFloats + sx]
                grid[gy * gridWidth + gx] = (val.isFinite && val > 0.15) ? val : 0
            }
        }
        return grid
    }

    private func showToast(_ text: String) {
        statusBanner = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if self?.statusBanner == text {
                self?.statusBanner = nil
            }
        }
    }

    private func seedSimulatorWalkPreview() {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 300))
        let img = renderer.image { ctx in
            UIColor(red: 0.72, green: 0.36, blue: 0.23, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 300))
        }
        wallSegments = [
            CatalogWallSegment(id: UUID(), label: "Wall A", roomName: roomName, start2D: SIMD2<Float>(-2, -1.5), end2D: SIMD2<Float>(2, -1.5), normal2D: SIMD2<Float>(0, 1)),
            CatalogWallSegment(id: UUID(), label: "Wall B", roomName: roomName, start2D: SIMD2<Float>(2, -1.5), end2D: SIMD2<Float>(2, 1.5), normal2D: SIMD2<Float>(-1, 0))
        ]
        capturedEntries = [
            CapturedWalkEntry(
                id: UUID(),
                item: CatalogArtworkItem(
                    id: UUID(),
                    title: "Study in Ochre",
                    artist: "Studio",
                    artworkDate: "2024",
                    notes: "",
                    roomName: roomName,
                    wallLabel: "Wall A",
                    widthMeters: 0.4064,
                    heightMeters: 0.5080,
                    mapPosition2D: SIMD2<Float>(0, -1.5),
                    captureQualityScore: 0.88,
                    createdAt: Date(),
                    scannedAt: Date(),
                    source: "Walk Scan"
                ),
                worldCenter: SIMD3<Float>(0, 1.4, -1.5),
                image: img
            )
        ]
    }
}
