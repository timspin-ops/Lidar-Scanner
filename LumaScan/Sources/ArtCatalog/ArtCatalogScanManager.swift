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
    var lastAnalyzeTimestamp: TimeInterval = 0
    var minArtSizeMeters: Float = 0.1524
    var unit: ArtMeasurementUnit = .inches
    var roomName: String = "Gallery Scan"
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
    @Published var autoCaptureEnabled: Bool = true
    @Published private(set) var capturedEntries: [CapturedWalkEntry] = []
    @Published private(set) var wallSegments: [CatalogWallSegment] = []
    @Published private(set) var liveBoxes: [LiveCatalogBox] = []
    @Published private(set) var statusBanner: String?
    @Published private(set) var trackingHint: String = "Walk slowly along walls — artworks auto-capture & crop"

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

    func start() {
        UIApplication.shared.isIdleTimerDisabled = true
        #if !targetEnvironment(simulator)
        guard ARWorldTrackingConfiguration.isSupported else {
            trackingHint = "ARKit unavailable on this device"
            return
        }
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.vertical, .horizontal]
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            config.frameSemantics.insert(.smoothedSceneDepth)
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        arSession.run(config, options: [.resetTracking, .removeExistingAnchors])
        #else
        seedSimulatorWalkPreview()
        #endif
    }

    func stop() {
        UIApplication.shared.isIdleTimerDisabled = false
        arSession.pause()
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

    func captureBestVisibleNow() {
        bridge.lock.lock()
        bridge.forceCaptureRequested = true
        bridge.lock.unlock()
        showToast("Capturing clearest visible frame...")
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

    // MARK: - Wall Clustering & Quality Scoring (Pure Logic, Tested)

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
            guard dot > 0.88 else { continue } // same facing direction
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
        // 1. Frontality: straight-on (camForward opposing wallNormal) scores highest
        let facing = max(0.0, min(1.0, simd_dot(-simd_normalize(camForward), simd_normalize(wallNormal))))

        // 2. Margin score: penalize frames clipped close to camera borders
        var marginScore: Float = 1.0
        for pt in screenCornersPortrait {
            let minEdge = min(min(pt.x, 1.0 - pt.x), min(pt.y, 1.0 - pt.y))
            if minEdge < 0.04 {
                marginScore = min(marginScore, max(0.0, minEdge / 0.04))
            }
        }

        // 3. Ideal viewing distance: 0.75m - 2.6m
        let distScore: Float
        if distance >= 0.75 && distance <= 2.6 {
            distScore = 1.0
        } else if distance < 0.75 {
            distScore = max(0.2, distance / 0.75)
        } else {
            distScore = max(0.2, 1.0 - (distance - 2.6) / 3.0)
        }

        // 4. Visual size & Vision confidence
        let confScore = max(0.0, min(1.0, confidence))
        return 0.45 * facing + 0.25 * marginScore + 0.15 * distScore + 0.15 * confScore
    }

    // MARK: - Perspective Rectification & Cropping

    nonisolated private func cropPerspectiveArtwork(
        from pixelBuffer: CVPixelBuffer,
        observation: VNRectangleObservation
    ) -> UIImage? {
        let baseCI = CIImage(cvPixelBuffer: pixelBuffer).oriented(.right)
        let extent = baseCI.extent
        guard extent.width > 64, extent.height > 64 else { return nil }

        func toCIPoint(_ norm: CGPoint) -> CIVector {
            CIVector(
                x: extent.origin.x + norm.x * extent.width,
                y: extent.origin.y + norm.y * extent.height
            )
        }

        guard let filter = CIFilter(name: "CIPerspectiveCorrection") else { return nil }
        filter.setValue(baseCI, forKey: kCIInputImageKey)
        filter.setValue(toCIPoint(observation.topLeft), forKey: "inputTopLeft")
        filter.setValue(toCIPoint(observation.topRight), forKey: "inputTopRight")
        filter.setValue(toCIPoint(observation.bottomRight), forKey: "inputBottomRight")
        filter.setValue(toCIPoint(observation.bottomLeft), forKey: "inputBottomLeft")

        guard let output = filter.outputImage else { return nil }
        let outExtent = output.extent
        guard outExtent.width >= 40, outExtent.height >= 40,
              let cgImage = ciContext.createCGImage(output, from: outExtent) else {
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
        let shouldRun = !bridge.isVisionBusy && (force || (frame.timestamp - bridge.lastAnalyzeTimestamp) >= 0.22)
        guard shouldRun else {
            bridge.lock.unlock()
            return
        }
        bridge.isVisionBusy = true
        bridge.forceCaptureRequested = false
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
        request.maximumObservations = 8
        request.minimumConfidence = 0.72
        request.minimumSize = 0.08
        request.minimumAspectRatio = 0.28
        request.quadratureTolerance = 16.0

        let handler = VNImageRequestHandler(cvPixelBuffer: packet.pixelBuffer, orientation: .right, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observations = request.results,
              !observations.isEmpty else {
            Task { @MainActor [weak self] in self?.liveBoxes = [] }
            return
        }

        let camForward = -SIMD3<Float>(packet.cameraTransform.columns.2.x, packet.cameraTransform.columns.2.y, packet.cameraTransform.columns.2.z)
        var overlayBoxes: [LiveCatalogBox] = []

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
                minDimensionMeters: packet.minDimensionMeters,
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
            let updatedSegments = bridge.wallClusters.map { $0.toSegment(roomName: packet.roomName) }
            let existingIdx = bridge.capturedItems.firstIndex { simd_length($0.worldCenter - art.worldCenter) < 0.30 }
            let existingID = existingIdx.map { bridge.capturedItems[$0].id }
            let existingQual = existingIdx.map { bridge.capturedItems[$0].quality } ?? 0
            bridge.lock.unlock()

            overlayBoxes.append(
                LiveCatalogBox(
                    corners: screenCorners,
                    label: "\(wallName) · \(packet.unit.formatDimensions(width: art.widthMeters, height: art.heightMeters))",
                    isCaptured: existingID != nil
                )
            )

            let minThresh: Float = packet.forceCapture ? 0.28 : 0.48
            let shouldSaveNew = (existingID == nil && quality >= minThresh)
            let shouldUpgrade = (existingID != nil && quality > existingQual + 0.06)

            if shouldSaveNew || shouldUpgrade {
                guard let cropped = cropPerspectiveArtwork(from: packet.pixelBuffer, observation: obs) else { continue }
                let entryID = existingID ?? UUID()
                let pos2D = SIMD2<Float>(art.worldCenter.x, art.worldCenter.z)

                bridge.lock.lock()
                if let idx = bridge.capturedItems.firstIndex(where: { $0.id == entryID }) {
                    bridge.capturedItems[idx] = (entryID, art.worldCenter, quality)
                } else {
                    bridge.capturedItems.append((entryID, art.worldCenter, quality))
                }
                bridge.lock.unlock()

                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.wallSegments = updatedSegments
                    if !self.autoCaptureEnabled && !packet.forceCapture { return }
                    if let idx = self.capturedEntries.firstIndex(where: { $0.id == entryID }) {
                        self.capturedEntries[idx].image = cropped
                        self.capturedEntries[idx].item.widthMeters = art.widthMeters
                        self.capturedEntries[idx].item.heightMeters = art.heightMeters
                        self.capturedEntries[idx].item.wallLabel = wallName
                        self.capturedEntries[idx].item.captureQualityScore = quality
                        self.capturedEntries[idx].worldCenter = art.worldCenter
                    } else {
                        let newItem = CatalogArtworkItem(
                            id: entryID,
                            title: "Artwork \(self.capturedEntries.count + 1)",
                            artistOrNotes: "",
                            roomName: packet.roomName,
                            wallLabel: wallName,
                            widthMeters: art.widthMeters,
                            heightMeters: art.heightMeters,
                            mapPosition2D: pos2D,
                            captureQualityScore: quality,
                            createdAt: Date(),
                            source: "Walk Scan"
                        )
                        self.capturedEntries.insert(
                            CapturedWalkEntry(id: entryID, item: newItem, worldCenter: art.worldCenter, image: cropped),
                            at: 0
                        )
                        self.showToast("Captured on \(wallName) · \(self.unit.formatDimensions(width: art.widthMeters, height: art.heightMeters))")
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    }
                }
            }
        }

        let boxesCopy = overlayBoxes
        Task { @MainActor [weak self] in
            self?.liveBoxes = boxesCopy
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
                    artistOrNotes: "",
                    roomName: roomName,
                    wallLabel: "Wall A",
                    widthMeters: 0.4064,
                    heightMeters: 0.5080,
                    mapPosition2D: SIMD2<Float>(0, -1.5),
                    captureQualityScore: 0.88,
                    createdAt: Date(),
                    source: "Walk Scan"
                ),
                worldCenter: SIMD3<Float>(0, 1.4, -1.5),
                image: img
            )
        ]
    }
}
