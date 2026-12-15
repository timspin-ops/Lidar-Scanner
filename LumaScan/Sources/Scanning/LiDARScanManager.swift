import ARKit
import Combine
import CoreImage
import Foundation
import simd
import UIKit

struct CapturedScanPayload {
    let scanID: UUID
    let mode: ScanMode
    let isDarkScan: Bool
    let rawMesh: ScanMesh
    let pointCloud: PointCloudData
    let keyframes: [KeyframeRecord]
    let keyframeImages: [UUID: Data]
    let keyframeDepths: [UUID: Data]
    let detectedPlanes: [DetectedPlane]
    let worldMap: ARWorldMap?
    let targetAnchorPosition: SIMD3<Float>?
    let coverageScore: Float
    let drawnFocusMin: SIMD3<Float>?
    let drawnFocusMax: SIMD3<Float>?
    let customScanName: String?

    init(
        scanID: UUID,
        mode: ScanMode,
        isDarkScan: Bool,
        rawMesh: ScanMesh,
        pointCloud: PointCloudData,
        keyframes: [KeyframeRecord],
        keyframeImages: [UUID: Data],
        keyframeDepths: [UUID: Data],
        detectedPlanes: [DetectedPlane],
        worldMap: ARWorldMap?,
        targetAnchorPosition: SIMD3<Float>?,
        coverageScore: Float,
        drawnFocusMin: SIMD3<Float>? = nil,
        drawnFocusMax: SIMD3<Float>? = nil,
        customScanName: String? = nil
    ) {
        self.scanID = scanID
        self.mode = mode
        self.isDarkScan = isDarkScan
        self.rawMesh = rawMesh
        self.pointCloud = pointCloud
        self.keyframes = keyframes
        self.keyframeImages = keyframeImages
        self.keyframeDepths = keyframeDepths
        self.detectedPlanes = detectedPlanes
        self.worldMap = worldMap
        self.targetAnchorPosition = targetAnchorPosition
        self.coverageScore = coverageScore
        self.drawnFocusMin = drawnFocusMin
        self.drawnFocusMax = drawnFocusMax
        self.customScanName = customScanName
    }
}

private final class CaptureState: @unchecked Sendable {
    let lock = NSLock()
    let processingQueue = DispatchQueue(label: "com.lumascan.lidar.processing", qos: .userInitiated)
    let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    weak var renderer: PointCloudRenderer?
    var tsdfVolume = SparseTSDFVolume(voxelSize: 0.008)
    var voxelGrid = SpatialVoxelGrid(voxelSize: 0.008)
    var scanMode: ScanMode = .object
    var maxDepthMeters: Float = 2.6
    var maxKeyframes: Int = 72
    var isDarkScan = false
    var healRegion: HealRegion?

    var isProcessingFrame = false
    var recordingFlag = false
    var lastFrameTimestamp: TimeInterval = 0
    var lastCameraPosition: SIMD3<Float>?
    var lastCameraForward: SIMD3<Float>?
    var lastKeyframePosition: SIMD3<Float>?
    var lastKeyframeForward: SIMD3<Float>?
    var targetAnchor: SIMD3<Float>?
    var drawnFocusBounds: (min: SIMD3<Float>, max: SIMD3<Float>)? = nil
    var customScanName: String? = nil
    var trailPoints: [SIMD3<Float>] = []
    var sectorHits = Array(repeating: Float(0), count: 12)
    var elevationHits = Array(repeating: Float(0), count: 3)
    var healSamplesCollected = 0
    var keyframes: [KeyframeRecord] = []
    var keyframeJPEGData: [UUID: Data] = [:]
    var keyframeDepthData: [UUID: Data] = [:]
    var latestMeshAnchors: [UUID: ARMeshAnchor] = [:]
    var latestPlaneAnchors: [UUID: ARPlaneAnchor] = [:]
    var lastOverlayRefreshTime: TimeInterval = 0
    var lastMaskRefreshTime: TimeInterval = 0
}

private final class OverlaySettingsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var mode: LiveOverlayMode = .qualityMap
    private var cameraHidden = false
    private var palette: NightPalette = .phosphor

    func setOverlayMode(_ newValue: LiveOverlayMode) {
        lock.lock(); mode = newValue; lock.unlock()
    }

    func setNightAppearance(hidden: Bool, palette: NightPalette) {
        lock.lock(); cameraHidden = hidden; self.palette = palette; lock.unlock()
    }

    func snapshot() -> (mode: LiveOverlayMode, cameraHidden: Bool, palette: NightPalette) {
        lock.lock()
        defer { lock.unlock() }
        return (mode, cameraHidden, palette)
    }
}

@MainActor
final class LiDARScanManager: NSObject, ObservableObject, ARSessionDelegate {
    @Published private(set) var isSessionRunning = false
    @Published private(set) var isRecording = false
    @Published private(set) var coaching = ScanCoachingState()
    @Published private(set) var isRelocalized = false
    @Published private(set) var healProgress: Float = 0
    @Published private(set) var radarPoints: [SIMD2<Float>] = []
    @Published private(set) var radarCameraPos: SIMD2<Float> = .zero
    @Published private(set) var radarCameraYaw: Float = 0
    @Published private(set) var hasDrawnFocusBox: Bool = false
    @Published private(set) var focusStatusMessage: String?

    @Published var overlayMode: LiveOverlayMode = .qualityMap {
        didSet { settingsBox.setOverlayMode(overlayMode) }
    }

    @Published var nightPalette: NightPalette = .phosphor {
        didSet {
            settingsBox.setNightAppearance(hidden: isDarkScanActive, palette: nightPalette)
            renderer?.setNightAppearance(cameraHidden: isDarkScanActive, palette: nightPalette)
        }
    }

    let session = ARSession()

    var renderer: PointCloudRenderer? {
        get { capture.renderer }
        set { capture.renderer = newValue }
    }

    private(set) var scanMode: ScanMode = .object
    private var isDarkScanActive = false
    private var hapticsEnabled = true

    nonisolated private let capture = CaptureState()
    nonisolated private let settingsBox = OverlaySettingsBox()

    private let impactFeedback = UIImpactFeedbackGenerator(style: .medium)
    private let tickFeedback = UIImpactFeedbackGenerator(style: .light)
    private let notifyFeedback = UINotificationFeedbackGenerator()
    private var lastTooFastHapticTime: TimeInterval = 0

    static var isLiDARAvailable: Bool {
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification)
            && ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth)
    }

    override init() {
        super.init()
        session.delegate = self
    }

    func startSession(
        mode: ScanMode,
        isDarkScan: Bool = false,
        healRegion: HealRegion? = nil,
        initialWorldMap: ARWorldMap? = nil,
        preferences: ScanPreferences? = nil
    ) {
        self.scanMode = mode
        self.isDarkScanActive = isDarkScan
        self.hapticsEnabled = preferences?.hapticsEnabled ?? true

        if let preferences {
            self.overlayMode = preferences.defaultOverlay
            self.nightPalette = preferences.nightPalette
        }

        let voxelSize = healRegion != nil ? Float(0.005) : (preferences?.voxelSize(for: mode) ?? mode.voxelSizeMeters)
        let maxDepth = preferences?.effectiveMaxDepth(for: mode) ?? mode.maxDepthMeters
        let maxKFs = healRegion != nil ? 28 : (preferences?.texturePreset.maxKeyframes ?? 72)
        settingsBox.setNightAppearance(hidden: isDarkScan, palette: nightPalette)
        renderer?.setNightAppearance(cameraHidden: isDarkScan, palette: nightPalette)

        capture.lock.lock()
        capture.scanMode = mode
        capture.maxDepthMeters = maxDepth
        capture.maxKeyframes = maxKFs
        capture.isDarkScan = isDarkScan
        capture.healRegion = healRegion
        capture.drawnFocusBounds = nil
        capture.customScanName = nil
        let truncMult: Float = (mode == .object || healRegion != nil) ? 2.2 : 3.0
        capture.tsdfVolume = SparseTSDFVolume(
            voxelSize: voxelSize,
            truncationMultiplier: truncMult,
            maxBlocks: mode == .space ? 18_000 : 14_000
        )
        capture.voxelGrid = SpatialVoxelGrid(voxelSize: voxelSize)
        capture.isProcessingFrame = false
        capture.recordingFlag = false
        capture.lastFrameTimestamp = 0
        capture.lastCameraPosition = nil
        capture.lastCameraForward = nil
        capture.lastKeyframePosition = nil
        capture.lastKeyframeForward = nil
        capture.targetAnchor = healRegion?.center
        capture.trailPoints.removeAll()
        capture.sectorHits = Array(repeating: 0, count: 12)
        capture.elevationHits = Array(repeating: 0, count: 3)
        capture.healSamplesCollected = 0
        capture.keyframes.removeAll()
        capture.keyframeJPEGData.removeAll()
        capture.keyframeDepthData.removeAll()
        capture.latestMeshAnchors.removeAll()
        capture.latestPlaneAnchors.removeAll()
        capture.lastOverlayRefreshTime = 0
        capture.lastMaskRefreshTime = 0
        capture.lock.unlock()

        isRecording = false
        isRelocalized = (initialWorldMap == nil)
        healProgress = 0
        radarPoints = []
        hasDrawnFocusBox = false
        focusStatusMessage = nil

        var initialCoaching = ScanCoachingState()
        initialCoaching.voxelResolutionMM = Int((voxelSize * 1000.0).rounded())
        coaching = initialCoaching

        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal, .vertical]
        config.environmentTexturing = .none
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            config.frameSemantics.insert(.smoothedSceneDepth)
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        if let initialWorldMap {
            config.initialWorldMap = initialWorldMap
        }

        session.run(config, options: [.resetTracking, .removeExistingAnchors])
        isSessionRunning = true
    }

    func pauseSession() {
        session.pause()
        isSessionRunning = false
        setRecording(false)
    }

    func setRecording(_ active: Bool) {
        capture.lock.lock()
        capture.recordingFlag = active
        capture.lock.unlock()
        isRecording = active
        if active {
            impactFeedback.impactOccurred()
        }
    }

    func resetCapture() {
        capture.lock.lock()
        let tsdf = capture.tsdfVolume
        let grid = capture.voxelGrid
        capture.recordingFlag = false
        capture.trailPoints.removeAll()
        capture.sectorHits = Array(repeating: 0, count: 12)
        capture.elevationHits = Array(repeating: 0, count: 3)
        capture.healSamplesCollected = 0
        capture.keyframes.removeAll()
        capture.keyframeJPEGData.removeAll()
        capture.keyframeDepthData.removeAll()
        if capture.healRegion == nil {
            capture.targetAnchor = nil
        }
        capture.lock.unlock()

        tsdf.reset()
        grid.reset()
        isRecording = false
        healProgress = 0
        radarPoints = []
    }

    func setCustomObjectName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        capture.lock.lock()
        capture.customScanName = trimmed.isEmpty ? nil : trimmed
        capture.lock.unlock()
    }

    func clearDrawnObjectFocus() {
        capture.lock.lock()
        capture.drawnFocusBounds = nil
        capture.maxDepthMeters = scanMode.maxDepthMeters
        capture.lock.unlock()
        hasDrawnFocusBox = false
        focusStatusMessage = nil
    }

    @discardableResult
    func setDrawnObjectFocus(rectNorm: CGRect, viewportSize: CGSize) -> Bool {
        guard let frame = session.currentFrame,
              let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth else {
            focusStatusMessage = "Aim at your object with LiDAR active first"
            return false
        }

        let orient = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.interfaceOrientation }
            .first ?? (viewportSize.width > viewportSize.height ? .landscapeRight : .portrait)

        let p0 = WallArtAnalyzer.viewportToPortraitNormalized(SIMD2<Float>(Float(rectNorm.minX), Float(rectNorm.minY)), orientation: orient)
        let p1 = WallArtAnalyzer.viewportToPortraitNormalized(SIMD2<Float>(Float(rectNorm.maxX), Float(rectNorm.maxY)), orientation: orient)
        let minPNX = max(0.02, min(0.98, min(p0.x, p1.x)))
        let maxPNX = max(0.02, min(0.98, max(p0.x, p1.x)))
        let minPNY = max(0.02, min(0.98, min(p0.y, p1.y)))
        let maxPNY = max(0.02, min(0.98, max(p0.y, p1.y)))

        let depthBuffer = depthData.depthMap
        CVPixelBufferLockBaseAddress(depthBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(depthBuffer) else { return false }

        let dW = CVPixelBufferGetWidth(depthBuffer)
        let dH = CVPixelBufferGetHeight(depthBuffer)
        let rowFloats = CVPixelBufferGetBytesPerRow(depthBuffer) / MemoryLayout<Float>.stride
        let ptr = base.assumingMemoryBound(to: Float.self)

        let cam = frame.camera
        let camT = cam.transform
        let res = cam.imageResolution
        let intr = cam.intrinsics
        let fxNorm = res.width > 0 ? Float(intr.columns.0.x) / Float(res.width) : 0.78
        let fyNorm = res.height > 0 ? Float(intr.columns.1.y) / Float(res.height) : 1.04
        let cxNorm = res.width > 0 ? Float(intr.columns.2.x) / Float(res.width) : 0.5
        let cyNorm = res.height > 0 ? Float(intr.columns.2.y) / Float(res.height) : 0.5

        // Sample portrait grid inside user's drawn box
        var pts: [SIMD3<Float>] = []
        var depths: [Float] = []
        for iy in 0..<8 {
            let ny = minPNY + (maxPNY - minPNY) * (Float(iy) + 0.5) / 8.0
            let sx = min(dW - 1, max(0, Int(ny * Float(dW))))
            for ix in 0..<8 {
                let nx = minPNX + (maxPNX - minPNX) * (Float(ix) + 0.5) / 8.0
                let sy = min(dH - 1, max(0, Int((1.0 - nx) * Float(dH))))
                let d = ptr[sy * rowFloats + sx]
                guard d.isFinite && d > 0.16 && d < 2.6 else { continue }
                depths.append(d)
                pts.append(
                    WallArtAnalyzer.unprojectPortraitNormalized(
                        nx: nx, ny: ny, depthMeters: d,
                        fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm,
                        cameraTransform: camT
                    )
                )
            }
        }
        guard !pts.isEmpty else {
            focusStatusMessage = "Move slightly closer and redraw around object"
            return false
        }

        // Keep foreground cluster within 0.25m of median depth so background walls stay out
        let sortedD = depths.sorted()
        let medD = sortedD[sortedD.count / 2]
        let fgPts = zip(pts, depths).compactMap { abs($0.1 - medD) <= 0.28 ? $0.0 : nil }
        guard !fgPts.isEmpty else { return false }

        var minB = fgPts[0]
        var maxB = fgPts[0]
        for p in fgPts {
            minB = simd_min(minB, p)
            maxB = simd_max(maxB, p)
        }
        let ext = maxB - minB
        let isSmall = max(ext.x, max(ext.y, ext.z)) < 0.42
        let padXZ: Float = isSmall ? 0.045 : 0.08
        let cropMin = SIMD3<Float>(minB.x - padXZ, minB.y + 0.008, minB.z - padXZ)
        let cropMax = SIMD3<Float>(maxB.x + padXZ, maxB.y + 0.06, maxB.z + padXZ)
        let center = (cropMin + cropMax) * 0.5

        capture.lock.lock()
        capture.targetAnchor = center
        capture.drawnFocusBounds = (cropMin, cropMax)
        capture.maxDepthMeters = min(2.4, medD + (isSmall ? 0.45 : 0.75))
        if isSmall {
            capture.tsdfVolume = SparseTSDFVolume(voxelSize: 0.004, truncationMultiplier: 2.2, maxBlocks: 14_000)
            capture.voxelGrid = SpatialVoxelGrid(voxelSize: 0.004)
        }
        capture.lock.unlock()

        hasDrawnFocusBox = true
        focusStatusMessage = isSmall
            ? "Object Locked (4mm detail) · Table excluded"
            : "Object Region Locked · Surrounding excluded"
        notifyFeedback.notificationOccurred(.success)
        return true
    }

    func finishAndBuildPayload() async -> CapturedScanPayload {
        setRecording(false)
        let worldMap: ARWorldMap? = await withCheckedContinuation { continuation in
            session.getCurrentWorldMap { map, _ in
                continuation.resume(returning: map)
            }
        }

        let (anchors, planeAnchors, capturedKeyframes, capturedImages, capturedDepths, anchorPos, tsdf, grid, currentMode, darkFlag, activeHeal, drawnBounds, customName) = capture.lock.withLock {
            (
                Array(capture.latestMeshAnchors.values),
                Array(capture.latestPlaneAnchors.values),
                capture.keyframes,
                capture.keyframeJPEGData,
                capture.keyframeDepthData,
                capture.targetAnchor,
                capture.tsdfVolume,
                capture.voxelGrid,
                capture.scanMode,
                capture.isDarkScan,
                capture.healRegion,
                capture.drawnFocusBounds,
                capture.customScanName
            )
        }

        let cov = coaching.overallCoverage

        return await Task.detached(priority: .userInitiated) {
            var mesh: ScanMesh
            if currentMode == .object && activeHeal == nil && capturedKeyframes.count >= 6 {
                let multiViewMesh = tsdf.extractMesh(minWeight: 1.8, minViews: 2, applyTaubinSmoothing: true)
                mesh = multiViewMesh.triangles.count >= 80
                    ? multiViewMesh
                    : tsdf.extractMesh(minWeight: 1.35, minViews: 1, applyTaubinSmoothing: true)
            } else {
                mesh = tsdf.extractMesh(minWeight: 1.35, minViews: 1, applyTaubinSmoothing: true)
            }
            if mesh.triangles.count < 60 && !anchors.isEmpty {
                mesh = MeshBuilder.buildWeldedMesh(from: anchors, voxelGrid: grid)
            }
            if !anchors.isEmpty && !mesh.isEmpty {
                Self.transferAnchorClassifications(to: &mesh, from: anchors)
            }
            let planes: [DetectedPlane] = planeAnchors.map { anchor in
                let t = anchor.transform
                let c4 = t * SIMD4<Float>(anchor.center.x, anchor.center.y, anchor.center.z, 1.0)
                let normal = simd_normalize(SIMD3<Float>(t.columns.1.x, t.columns.1.y, t.columns.1.z))
                let clsRaw: UInt8
                switch anchor.classification {
                case .wall: clsRaw = MeshSemanticClass.wall.rawValue
                case .floor: clsRaw = MeshSemanticClass.floor.rawValue
                case .ceiling: clsRaw = MeshSemanticClass.ceiling.rawValue
                case .table: clsRaw = MeshSemanticClass.table.rawValue
                case .seat: clsRaw = MeshSemanticClass.seat.rawValue
                case .window: clsRaw = MeshSemanticClass.window.rawValue
                case .door: clsRaw = MeshSemanticClass.door.rawValue
                default: clsRaw = MeshSemanticClass.none.rawValue
                }
                return DetectedPlane(
                    center: SIMD3<Float>(c4.x, c4.y, c4.z),
                    normal: normal,
                    extent: SIMD2<Float>(anchor.planeExtent.width, anchor.planeExtent.height),
                    classification: clsRaw,
                    transformMatrix: KeyframeRecord.flatten(t)
                )
            }
            let cloud = grid.extractPointCloud(minObservations: 1, applyOutlierFilter: true)
            return CapturedScanPayload(
                scanID: UUID(),
                mode: currentMode,
                isDarkScan: darkFlag,
                rawMesh: mesh,
                pointCloud: cloud,
                keyframes: capturedKeyframes,
                keyframeImages: capturedImages,
                keyframeDepths: capturedDepths,
                detectedPlanes: planes,
                worldMap: worldMap,
                targetAnchorPosition: anchorPos,
                coverageScore: cov,
                drawnFocusMin: drawnBounds?.min,
                drawnFocusMax: drawnBounds?.max,
                customScanName: customName
            )
        }.value
    }

    /// Propagates ARKit's semantic floor/wall/table classifications onto TSDF vertices/faces for smart object isolation.
    nonisolated private static func transferAnchorClassifications(to mesh: inout ScanMesh, from anchors: [ARMeshAnchor]) {
        let cellSize: Float = 0.08
        struct CellKey: Hashable { let x: Int32; let y: Int32; let z: Int32 }
        var classMap: [CellKey: UInt8] = [:]

        for anchor in anchors {
            let geom = anchor.geometry
            let cSrc = geom.classification
            let vSrc = geom.vertices
            let fElem = geom.faces
            guard let cSrc else { continue }
            let vPtr = vSrc.buffer.contents().advanced(by: vSrc.offset)
            let cPtr = cSrc.buffer.contents().advanced(by: cSrc.offset)
            let fPtr = fElem.buffer.contents()
            let tMat = anchor.transform

            let step = max(1, fElem.count / 2000)
            for f in stride(from: 0, to: fElem.count, by: step) {
                let cls = cPtr.advanced(by: f * cSrc.stride).assumingMemoryBound(to: UInt8.self).pointee
                guard cls != 0 else { continue }
                var idx0: UInt32 = 0
                if fElem.bytesPerIndex == 2 {
                    var u16: UInt16 = 0
                    memcpy(&u16, fPtr.advanced(by: f * 3 * 2), 2)
                    idx0 = UInt32(u16)
                } else {
                    memcpy(&idx0, fPtr.advanced(by: f * 3 * 4), 4)
                }
                guard Int(idx0) < vSrc.count else { continue }
                var lv = SIMD3<Float>.zero
                memcpy(&lv, vPtr.advanced(by: Int(idx0) * vSrc.stride), MemoryLayout<SIMD3<Float>>.size)
                let wp4 = tMat * SIMD4<Float>(lv.x, lv.y, lv.z, 1.0)
                let ck = CellKey(
                    x: Int32(floor(wp4.x / cellSize)),
                    y: Int32(floor(wp4.y / cellSize)),
                    z: Int32(floor(wp4.z / cellSize))
                )
                classMap[ck] = cls
            }
        }

        guard !classMap.isEmpty else { return }
        var newClasses = [UInt8](repeating: 0, count: mesh.triangles.count)
        for (fi, tri) in mesh.triangles.enumerated() {
            let v0 = mesh.vertices[Int(tri.x)]
            let v1 = mesh.vertices[Int(tri.y)]
            let v2 = mesh.vertices[Int(tri.z)]
            let cPos = (v0 + v1 + v2) / 3.0
            let crossN = simd_cross(v1 - v0, v2 - v0)
            let len = simd_length(crossN)
            let faceNormal = len > 1e-7 ? (crossN / len) : SIMD3<Float>(0, 1, 0)
            let ck = CellKey(
                x: Int32(floor(cPos.x / cellSize)),
                y: Int32(floor(cPos.y / cellSize)),
                z: Int32(floor(cPos.z / cellSize))
            )
            if let cls = classMap[ck] {
                if cls == MeshSemanticClass.floor.rawValue || cls == MeshSemanticClass.ceiling.rawValue || cls == MeshSemanticClass.table.rawValue {
                    if abs(faceNormal.y) > 0.78 {
                        newClasses[fi] = cls
                    }
                } else if cls == MeshSemanticClass.wall.rawValue || cls == MeshSemanticClass.door.rawValue || cls == MeshSemanticClass.window.rawValue {
                    if abs(faceNormal.y) < 0.30 {
                        newClasses[fi] = cls
                    }
                } else {
                    newClasses[fi] = cls
                }
            }
        }
        mesh.faceClassifications = newClasses
    }

    // MARK: - ARSessionDelegate

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let camTransform = frame.camera.transform
        let camPos = SIMD3<Float>(camTransform.columns.3.x, camTransform.columns.3.y, camTransform.columns.3.z)
        let camForward = -SIMD3<Float>(camTransform.columns.2.x, camTransform.columns.2.y, camTransform.columns.2.z)
        let trackingState = frame.camera.trackingState
        let timestamp = frame.timestamp
        let settings = settingsBox.snapshot()

        capture.lock.lock()
        let alreadyBusy = capture.isProcessingFrame
        let currentlyRecording = capture.recordingFlag
        let currentMode = capture.scanMode
        let maxDepthRange = capture.maxDepthMeters
        let darkFlag = capture.isDarkScan
        let activeHeal = capture.healRegion
        let prevPos = capture.lastCameraPosition
        let prevTime = capture.lastFrameTimestamp
        let currentTarget = capture.targetAnchor
        let prevOverlayTime = capture.lastOverlayRefreshTime
        let prevMaskTime = capture.lastMaskRefreshTime
        let tsdf = capture.tsdfVolume
        let grid = capture.voxelGrid
        if !alreadyBusy {
            capture.isProcessingFrame = true
        }
        capture.lock.unlock()

        // Push latest camera frame immediately to Metal renderer
        capture.renderer?.update(
            frame: frame,
            overlayMode: settings.mode,
            cameraFeedHidden: settings.cameraHidden || darkFlag,
            nightPalette: settings.palette,
            haloCenter: currentTarget,
            haloRadius: activeHeal?.radius ?? (currentMode == .object ? 0.25 : 0),
            isHealMode: activeHeal != nil
        )

        guard !alreadyBusy else { return }

        capture.processingQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.capture.lock.lock()
                self.capture.isProcessingFrame = false
                self.capture.lock.unlock()
            }

            let dt = prevTime > 0 ? max(0.001, timestamp - prevTime) : 0.033
            let speed = prevPos.map { simd_distance(camPos, $0) / Float(dt) } ?? 0
            let speedStatus: SpeedCoachingStatus = speed > 0.45 ? .tooFast : .good

            let centerDepth = self.sampleCenterDepth(frame: frame)
            let distStatus = self.evaluateDistance(centerDepth, mode: currentMode, heal: activeHeal)
            let (trackingMsg, trackingNormal, trackingLimited, relocalized) = self.describeTracking(trackingState, hasHeal: activeHeal != nil)

            var anchorPoint = currentTarget
            if currentlyRecording && anchorPoint == nil && currentMode == .object,
               let d = centerDepth, d > 0.22, d < 2.6 {
                anchorPoint = camPos + simd_normalize(camForward) * d
            }

            let canCapture = currentlyRecording && trackingNormal && (activeHeal == nil || relocalized)
            var didLockKeyframe = false

            let focusMode = (currentMode == .object && activeHeal == nil)
            let focusCenter: SIMD3<Float>? = focusMode ? anchorPoint : nil
            let focusRadius: Float? = (focusMode && anchorPoint != nil) ? 0.55 : nil
            let fgMaxDepth: Float? = focusMode ? centerDepth.map { min(maxDepthRange, $0 + 0.32) } : nil

            if canCapture {
                let rayStride = activeHeal != nil ? 2 : (currentMode == .object ? 2 : 3)
                var integratedRays = 0
                let depthData = focusMode
                    ? (frame.sceneDepth ?? frame.smoothedSceneDepth)
                    : (frame.smoothedSceneDepth ?? frame.sceneDepth)
                if let depthData {
                    integratedRays = tsdf.integrateDepthFrame(
                        depthBuffer: depthData.depthMap,
                        confidenceBuffer: depthData.confidenceMap,
                        imageBuffer: frame.capturedImage,
                        cameraTransform: camTransform,
                        intrinsics: frame.camera.intrinsics,
                        imageWidth: CVPixelBufferGetWidth(frame.capturedImage),
                        imageHeight: CVPixelBufferGetHeight(frame.capturedImage),
                        maxDepth: maxDepthRange,
                        pixelStride: rayStride,
                        healRegion: activeHeal,
                        focusCenter: focusCenter,
                        focusRadius: focusRadius,
                        foregroundMaxDepth: fgMaxDepth,
                        enableFreeSpaceCarving: focusMode,
                        strictEdgeFilter: focusMode || activeHeal != nil,
                        captureColor: !darkFlag
                    )
                }

                self.ingestPointCloudSamples(
                    frame: frame,
                    mode: currentMode,
                    healRegion: activeHeal,
                    focusCenter: focusCenter,
                    focusRadius: focusRadius,
                    foregroundMaxDepth: fgMaxDepth,
                    grid: grid,
                    darkMode: darkFlag
                )
                if !darkFlag {
                    didLockKeyframe = self.maybeCaptureKeyframe(
                        frame: frame,
                        camPos: camPos,
                        camForward: camForward,
                        speed: speed,
                        healRegion: activeHeal
                    )
                }

                self.capture.lock.lock()
                if self.capture.trailPoints.last.map({ simd_distance($0, camPos) > 0.08 }) ?? true {
                    self.capture.trailPoints.append(camPos)
                    if self.capture.trailPoints.count > 240 {
                        self.capture.trailPoints.removeFirst()
                    }
                }
                if let anchor = anchorPoint {
                    let offset = camPos - anchor
                    let horiz = SIMD2<Float>(offset.x, offset.z)
                    if simd_length(horiz) > 0.15 {
                        var angle = atan2(horiz.y, horiz.x)
                        if angle < 0 { angle += .pi * 2 }
                        let sector = min(11, max(0, Int((angle / (.pi * 2)) * 12.0)))
                        self.capture.sectorHits[sector] = min(1.0, self.capture.sectorHits[sector] + 0.18)

                        let pitch = atan2(offset.y, simd_length(horiz))
                        if pitch < -0.08 {
                            self.capture.elevationHits[0] = min(1.0, self.capture.elevationHits[0] + 0.14)
                        } else if pitch > 0.24 {
                            self.capture.elevationHits[2] = min(1.0, self.capture.elevationHits[2] + 0.14)
                        } else {
                            self.capture.elevationHits[1] = min(1.0, self.capture.elevationHits[1] + 0.14)
                        }
                    }
                }
                if activeHeal != nil {
                    self.capture.healSamplesCollected += max(1, integratedRays / 85)
                }
                self.capture.lock.unlock()
            }

            // Compute live GPU Quality / Unscanned Mask at ~12 Hz even before Record is pressed
            var maskBytes: [UInt8]? = nil
            var unscannedRatio: Float = 1.0
            var roughRatio: Float = 0
            var studioRatio: Float = 0
            var avgQuality: Float = 0
            var unscannedDir: SIMD2<Float> = .zero
            if (timestamp - prevMaskTime) > 0.08,
               let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth {
                let res = tsdf.computeCoverageMask(
                    depthBuffer: depthData.depthMap,
                    cameraTransform: camTransform,
                    intrinsics: frame.camera.intrinsics,
                    imageWidth: CVPixelBufferGetWidth(frame.capturedImage),
                    imageHeight: CVPixelBufferGetHeight(frame.capturedImage),
                    maxDepth: maxDepthRange,
                    outWidth: 96,
                    outHeight: 72
                )
                maskBytes = res.bytes
                unscannedRatio = res.unscannedRatio
                roughRatio = res.roughRatio
                studioRatio = res.studioRatio
                avgQuality = res.averageQuality
                unscannedDir = res.unscannedScreenDir

                self.capture.lock.lock()
                self.capture.lastMaskRefreshTime = timestamp
                self.capture.lock.unlock()
            }

            var updatedPoints: [(SIMD4<Float>, SIMD4<Float>)]? = nil
            var updatedMeshVerts: [(SIMD4<Float>, SIMD4<Float>)]? = nil
            var updatedTrail: [SIMD3<Float>]? = nil
            var nextRadarPts: [SIMD2<Float>]? = nil

            if (timestamp - prevOverlayTime) > 0.20 {
                let latestSettings = self.settingsBox.snapshot()
                if latestSettings.mode != .clean {
                    updatedPoints = grid.snapshotRenderVertices(maxCount: 35_000)
                }
                if latestSettings.mode == .wireframe {
                    updatedMeshVerts = self.buildMeshOverlaySnapshot(grid: grid)
                }
                nextRadarPts = tsdf.buildTopDownRadarPoints(maxPoints: 650)
                self.capture.lock.lock()
                updatedTrail = self.capture.trailPoints
                self.capture.lastOverlayRefreshTime = timestamp
                self.capture.lock.unlock()
            }

            self.capture.lock.lock()
            self.capture.lastCameraPosition = camPos
            self.capture.lastCameraForward = camForward
            self.capture.lastFrameTimestamp = timestamp
            self.capture.targetAnchor = anchorPoint
            let sectors = self.capture.sectorHits
            let elevations = self.capture.elevationHits
            let kfCount = self.capture.keyframes.count
            let triCount = self.capture.latestMeshAnchors.values.reduce(0) { $0 + $1.geometry.faces.count }
            let healSamples = self.capture.healSamplesCollected
            self.capture.lock.unlock()

            let ptCount = grid.count
            let voxelCount = tsdf.estimatedSurfaceVoxelCount
            let sectorAvg = sectors.reduce(0, +) / Float(sectors.count)
            let elevAvg = elevations.reduce(0, +) / Float(elevations.count)
            let overallCov: Float = currentMode == .object
                ? min(1.0, 0.72 * sectorAvg + 0.28 * elevAvg)
                : min(1.0, Float(voxelCount) / 220_000.0)

            let guidance = self.buildGuidanceHint(
                isRecording: currentlyRecording,
                trackingNormal: trackingNormal,
                relocalized: relocalized,
                hasHeal: activeHeal != nil,
                isDark: darkFlag,
                speedStatus: speedStatus,
                distanceStatus: distStatus,
                unscannedRatio: unscannedRatio,
                roughRatio: roughRatio,
                studioRatio: studioRatio,
                unscannedDir: unscannedDir,
                overallCov: overallCov
            )

            let nextCoaching = ScanCoachingState(
                trackingMessage: trackingMsg,
                isTrackingNormal: trackingNormal,
                isTrackingLimited: trackingLimited,
                distanceMeters: centerDepth,
                distanceStatus: distStatus,
                speedStatus: speedStatus,
                sectorCoverage: sectors,
                elevationCoverage: elevations,
                overallCoverage: overallCov,
                coveragePercent: min(100, overallCov * 100),
                unscannedRatio: maskBytes != nil ? unscannedRatio : 1.0,
                roughRatio: maskBytes != nil ? roughRatio : 0,
                studioRatio: maskBytes != nil ? studioRatio : 0,
                qualityScore: maskBytes != nil ? avgQuality : 0,
                unscannedDirection: maskBytes != nil ? unscannedDir : .zero,
                pointCount: ptCount,
                meshTriangleCount: max(triCount, voxelCount / 6),
                voxelCount: voxelCount,
                voxelResolutionMM: Int((tsdf.voxelSize * 1000.0).rounded()),
                keyframeCount: kfCount,
                guidanceIcon: guidance.icon,
                guidanceHint: guidance.hint
            )

            let healPct: Float = activeHeal != nil ? min(1.0, Float(healSamples) / 40.0) : 0
            let latestSettings = self.settingsBox.snapshot()

            if maskBytes != nil || updatedPoints != nil || updatedMeshVerts != nil || updatedTrail != nil {
                self.capture.renderer?.update(
                    frame: nil,
                    overlayMode: latestSettings.mode,
                    cameraFeedHidden: latestSettings.cameraHidden || darkFlag,
                    nightPalette: latestSettings.palette,
                    coverageMaskBytes: maskBytes,
                    coverageMaskSize: maskBytes != nil ? (96, 72) : nil,
                    pointVertices: updatedPoints,
                    meshVertices: updatedMeshVerts,
                    cameraTrail: updatedTrail,
                    haloCenter: anchorPoint,
                    haloRadius: activeHeal?.radius ?? (currentMode == .object ? 0.25 : 0),
                    isHealMode: activeHeal != nil
                )
            }

            let camYaw = atan2(camForward.x, -camForward.z)
            let camPos2D = SIMD2<Float>(camPos.x, camPos.z)

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.coaching = nextCoaching
                self.radarCameraPos = camPos2D
                self.radarCameraYaw = camYaw
                if let nextRadarPts {
                    self.radarPoints = nextRadarPts
                }
                if didLockKeyframe && self.hapticsEnabled {
                    self.tickFeedback.impactOccurred(intensity: 0.45)
                }
                if self.hapticsEnabled && speedStatus == .tooFast && currentlyRecording && (timestamp - self.lastTooFastHapticTime) > 1.8 {
                    self.lastTooFastHapticTime = timestamp
                    self.notifyFeedback.notificationOccurred(.warning)
                }
                if activeHeal != nil {
                    let wasRelocalized = self.isRelocalized
                    self.isRelocalized = relocalized
                    if !wasRelocalized && relocalized {
                        self.notifyFeedback.notificationOccurred(.success)
                    }
                    self.healProgress = healPct
                }
            }
        }
    }

    nonisolated func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        let meshAnchors = anchors.compactMap { $0 as? ARMeshAnchor }
        let planeAnchors = anchors.compactMap { $0 as? ARPlaneAnchor }
        guard !meshAnchors.isEmpty || !planeAnchors.isEmpty else { return }
        capture.lock.lock()
        for a in meshAnchors { capture.latestMeshAnchors[a.identifier] = a }
        for p in planeAnchors { capture.latestPlaneAnchors[p.identifier] = p }
        capture.lock.unlock()
    }

    nonisolated func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        let meshAnchors = anchors.compactMap { $0 as? ARMeshAnchor }
        let planeAnchors = anchors.compactMap { $0 as? ARPlaneAnchor }
        guard !meshAnchors.isEmpty || !planeAnchors.isEmpty else { return }
        capture.lock.lock()
        for a in meshAnchors { capture.latestMeshAnchors[a.identifier] = a }
        for p in planeAnchors { capture.latestPlaneAnchors[p.identifier] = p }
        capture.lock.unlock()
    }

    nonisolated func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        let meshIDs = anchors.compactMap { ($0 as? ARMeshAnchor)?.identifier }
        let planeIDs = anchors.compactMap { ($0 as? ARPlaneAnchor)?.identifier }
        guard !meshIDs.isEmpty || !planeIDs.isEmpty else { return }
        capture.lock.lock()
        for id in meshIDs { capture.latestMeshAnchors.removeValue(forKey: id) }
        for id in planeIDs { capture.latestPlaneAnchors.removeValue(forKey: id) }
        capture.lock.unlock()
    }

    // MARK: - Depth & Keyframe Ingestion

    nonisolated private func sampleCenterDepth(frame: ARFrame) -> Float? {
        guard let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth else { return nil }
        let depthMap = depthData.depthMap
        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(depthMap) else { return nil }
        let width = CVPixelBufferGetWidth(depthMap)
        let height = CVPixelBufferGetHeight(depthMap)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(depthMap)

        var samples: [Float] = []
        let cx = width / 2
        let cy = height / 2
        for dy in stride(from: -12, through: 12, by: 6) {
            for dx in stride(from: -12, through: 12, by: 6) {
                let x = min(max(0, cx + dx), width - 1)
                let y = min(max(0, cy + dy), height - 1)
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float32.self)
                let d = row[x]
                if d.isFinite && d > 0.1 && d < 8.0 {
                    samples.append(d)
                }
            }
        }
        guard !samples.isEmpty else { return nil }
        samples.sort()
        return samples[samples.count / 2]
    }

    nonisolated private func ingestPointCloudSamples(
        frame: ARFrame,
        mode: ScanMode,
        healRegion: HealRegion?,
        focusCenter: SIMD3<Float>? = nil,
        focusRadius: Float? = nil,
        foregroundMaxDepth: Float? = nil,
        grid: SpatialVoxelGrid,
        darkMode: Bool
    ) {
        guard let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth,
              let confMap = depthData.confidenceMap else {
            return
        }

        let depthBuffer = depthData.depthMap
        let imageBuffer = frame.capturedImage

        CVPixelBufferLockBaseAddress(depthBuffer, .readOnly)
        CVPixelBufferLockBaseAddress(confMap, .readOnly)
        if !darkMode { CVPixelBufferLockBaseAddress(imageBuffer, .readOnly) }
        defer {
            CVPixelBufferUnlockBaseAddress(depthBuffer, .readOnly)
            CVPixelBufferUnlockBaseAddress(confMap, .readOnly)
            if !darkMode { CVPixelBufferUnlockBaseAddress(imageBuffer, .readOnly) }
        }

        guard let depthBase = CVPixelBufferGetBaseAddress(depthBuffer),
              let confBase = CVPixelBufferGetBaseAddress(confMap) else {
            return
        }

        let yBase = darkMode ? nil : CVPixelBufferGetBaseAddressOfPlane(imageBuffer, 0)
        let cbcrBase = darkMode ? nil : CVPixelBufferGetBaseAddressOfPlane(imageBuffer, 1)

        let dWidth = CVPixelBufferGetWidth(depthBuffer)
        let dHeight = CVPixelBufferGetHeight(depthBuffer)
        let dStride = CVPixelBufferGetBytesPerRow(depthBuffer)
        let cStride = CVPixelBufferGetBytesPerRow(confMap)

        let imgW = CVPixelBufferGetWidth(imageBuffer)
        let imgH = CVPixelBufferGetHeight(imageBuffer)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, 0)
        let cbcrStride = CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, 1)

        let intr = frame.camera.intrinsics
        let scaleX = Float(dWidth) / Float(max(1, imgW))
        let scaleY = Float(dHeight) / Float(max(1, imgH))
        let fx = intr.columns.0.x * scaleX
        let fy = intr.columns.1.y * scaleY
        let cx = intr.columns.2.x * scaleX
        let cy = intr.columns.2.y * scaleY

        let camToWorld = frame.camera.transform
        let maxRange = foregroundMaxDepth.map { min(mode.maxDepthMeters, $0) } ?? mode.maxDepthMeters
        let step = healRegion != nil ? 3 : 4
        let healRadiusSq = healRegion.map { ($0.radius * 1.15) * ($0.radius * 1.15) }
        let focusRadiusSq = (focusCenter != nil && focusRadius != nil) ? (focusRadius! * focusRadius!) : nil

        for dy in stride(from: 4, to: dHeight - 4, by: step) {
            let depthRow = depthBase.advanced(by: dy * dStride).assumingMemoryBound(to: Float32.self)
            let confRow = confBase.advanced(by: dy * cStride).assumingMemoryBound(to: UInt8.self)

            for dx in stride(from: 4, to: dWidth - 4, by: step) {
                let confLevel = confRow[dx]
                guard confLevel >= 1 else { continue }
                let z = depthRow[dx]
                guard z.isFinite, z > 0.16, z < maxRange else { continue }

                let xCam = (Float(dx) - cx) * z / fx
                let yCam = -((Float(dy) - cy) * z / fy)
                let worldPt4 = camToWorld * SIMD4<Float>(xCam, yCam, -z, 1.0)
                let worldPos = SIMD3<Float>(worldPt4.x, worldPt4.y, worldPt4.z)

                if let region = healRegion, let rSq = healRadiusSq {
                    if simd_length_squared(worldPos - region.center) > rSq {
                        continue
                    }
                }
                if let fc = focusCenter, let fSq = focusRadiusSq {
                    if simd_length_squared(worldPos - fc) > fSq {
                        continue
                    }
                }

                var col = SIMD3<Float>(0.78, 0.80, 0.84)
                if let yBase, let cbcrBase {
                    let ix = min(imgW - 1, max(0, Int(Float(dx) / scaleX)))
                    let iy = min(imgH - 1, max(0, Int(Float(dy) / scaleY)))
                    let yVal = Float(yBase.advanced(by: iy * yStride + ix).assumingMemoryBound(to: UInt8.self).pointee) / 255.0
                    let cbcrPtr = cbcrBase.advanced(by: (iy / 2) * cbcrStride + (ix / 2) * 2).assumingMemoryBound(to: UInt8.self)
                    let cb = Float(cbcrPtr[0]) / 255.0 - 0.5
                    let cr = Float(cbcrPtr[1]) / 255.0 - 0.5
                    col = SIMD3<Float>(
                        min(1, max(0, yVal + 1.402 * cr)),
                        min(1, max(0, yVal - 0.344136 * cb - 0.714136 * cr)),
                        min(1, max(0, yVal + 1.772 * cb))
                    )
                }

                let confWeight: Float = confLevel == 2 ? 1.0 : 0.45
                grid.insert(position: worldPos, color: col, confidence: confWeight)
            }
        }
    }

    nonisolated private func maybeCaptureKeyframe(
        frame: ARFrame,
        camPos: SIMD3<Float>,
        camForward: SIMD3<Float>,
        speed: Float,
        healRegion: HealRegion?
    ) -> Bool {
        guard speed < 0.38 else { return false }

        capture.lock.lock()
        let count = capture.keyframes.count
        let maxKFs = capture.maxKeyframes
        let existingKFs = capture.keyframes
        let lastPos = capture.lastKeyframePosition
        let lastFwd = capture.lastKeyframeForward
        capture.lock.unlock()

        let movedEnough = lastPos.map { simd_distance($0, camPos) >= (healRegion != nil ? 0.08 : 0.13) } ?? true
        let rotatedEnough = lastFwd.map { simd_dot(simd_normalize($0), simd_normalize(camForward)) < 0.93 } ?? true
        guard movedEnough || rotatedEnough else { return false }

        let sharpness = computeSharpness(pixelBuffer: frame.capturedImage)
        guard sharpness > 10.0 || count < 4 else { return false }

        // If keyframe buffer is full, replace the blurriest frame if this new frame is noticeably sharper
        var replaceID: UUID? = nil
        if count >= maxKFs {
            if let weakest = existingKFs.min(by: { $0.sharpnessScore < $1.sharpnessScore }),
               sharpness > weakest.sharpnessScore * 1.15 {
                replaceID = weakest.id
            } else {
                return false
            }
        }

        let ciImage = CIImage(cvPixelBuffer: frame.capturedImage)
        guard let cgImage = capture.ciContext.createCGImage(ciImage, from: ciImage.extent),
              let jpeg = UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.88) else {
            return false
        }

        let id = UUID()
        var depthFilename: String? = nil
        var depthW: Int? = nil
        var depthH: Int? = nil
        var serializedDepth: Data? = nil

        if let depthBuf = (frame.smoothedSceneDepth ?? frame.sceneDepth)?.depthMap {
            let compacted = extractCompactDepthMap(from: depthBuf, targetW: 128, targetH: 96)
            depthW = compacted.width
            depthH = compacted.height
            depthFilename = "\(id.uuidString).depth"
            serializedDepth = compacted.encodeBinary()
        }

        let record = KeyframeRecord(
            id: id,
            imageFilename: "\(id.uuidString).jpg",
            timestamp: frame.timestamp,
            transformMatrix: KeyframeRecord.flatten(frame.camera.transform),
            intrinsics: KeyframeRecord.flatten(frame.camera.intrinsics),
            imageWidth: CVPixelBufferGetWidth(frame.capturedImage),
            imageHeight: CVPixelBufferGetHeight(frame.capturedImage),
            sharpnessScore: sharpness,
            cameraPosition: [camPos.x, camPos.y, camPos.z],
            depthFilename: depthFilename,
            depthWidth: depthW,
            depthHeight: depthH
        )

        capture.lock.lock()
        if let oldID = replaceID {
            capture.keyframes.removeAll { $0.id == oldID }
            capture.keyframeJPEGData.removeValue(forKey: oldID)
            capture.keyframeDepthData.removeValue(forKey: oldID)
        }
        capture.keyframes.append(record)
        capture.keyframeJPEGData[id] = jpeg
        if let serializedDepth {
            capture.keyframeDepthData[id] = serializedDepth
        }
        capture.lastKeyframePosition = camPos
        capture.lastKeyframeForward = camForward
        capture.lock.unlock()
        return true
    }

    nonisolated private func extractCompactDepthMap(from depthBuffer: CVPixelBuffer, targetW: Int, targetH: Int) -> KeyframeDepthMap {
        CVPixelBufferLockBaseAddress(depthBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(depthBuffer) else {
            return KeyframeDepthMap(width: targetW, height: targetH, depthsMeters: [Float](repeating: 0, count: targetW * targetH))
        }
        let w = CVPixelBufferGetWidth(depthBuffer)
        let h = CVPixelBufferGetHeight(depthBuffer)
        let strideBytes = CVPixelBufferGetBytesPerRow(depthBuffer)
        var out = [Float](repeating: 0, count: targetW * targetH)

        for ty in 0..<targetH {
            let sy = min(h - 1, max(0, Int((Float(ty) + 0.5) / Float(targetH) * Float(h))))
            let row = base.advanced(by: sy * strideBytes).assumingMemoryBound(to: Float32.self)
            for tx in 0..<targetW {
                let sx = min(w - 1, max(0, Int((Float(tx) + 0.5) / Float(targetW) * Float(w))))
                let val = row[sx]
                out[ty * targetW + tx] = (val.isFinite && val > 0.05 && val < 20.0) ? val : 0
            }
        }
        return KeyframeDepthMap(width: targetW, height: targetH, depthsMeters: out)
    }

    nonisolated private func computeSharpness(pixelBuffer: CVPixelBuffer) -> Float {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return 0 }
        let w = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let h = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let strideBytes = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        guard w > 32, h > 32 else { return 0 }

        var sumSq: Float = 0
        var count = 0
        for y in stride(from: h / 4, to: (3 * h) / 4, by: 12) {
            let row = yBase.advanced(by: y * strideBytes).assumingMemoryBound(to: UInt8.self)
            let rowUp = yBase.advanced(by: (y - 1) * strideBytes).assumingMemoryBound(to: UInt8.self)
            let rowDn = yBase.advanced(by: (y + 1) * strideBytes).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: w / 4, to: (3 * w) / 4, by: 12) {
                let lap = Float(rowUp[x]) + Float(rowDn[x]) + Float(row[x - 1]) + Float(row[x + 1]) - 4.0 * Float(row[x])
                sumSq += lap * lap
                count += 1
            }
        }
        return count > 0 ? sqrt(sumSq / Float(count)) : 0
    }

    nonisolated private func buildMeshOverlaySnapshot(grid: SpatialVoxelGrid) -> [(SIMD4<Float>, SIMD4<Float>)] {
        capture.lock.lock()
        let anchors = Array(capture.latestMeshAnchors.values)
        capture.lock.unlock()
        guard !anchors.isEmpty else { return [] }

        var out: [(SIMD4<Float>, SIMD4<Float>)] = []
        let maxTrisTotal = 9000
        let strideFactor = max(1, anchors.reduce(0) { $0 + $1.geometry.faces.count } / maxTrisTotal)

        for anchor in anchors {
            let geom = anchor.geometry
            let vSrc = geom.vertices
            let nSrc = geom.normals
            let fElem = geom.faces
            let tMat = anchor.transform

            let vPtr = vSrc.buffer.contents().advanced(by: vSrc.offset)
            let nPtr = nSrc.buffer.contents().advanced(by: nSrc.offset)
            let fPtr = fElem.buffer.contents()

            for f in stride(from: 0, to: fElem.count, by: strideFactor) {
                let idxBase = f * 3 * fElem.bytesPerIndex
                let i0 = readIndex(fPtr, offset: idxBase, bytesPerIndex: fElem.bytesPerIndex)
                let i1 = readIndex(fPtr, offset: idxBase + fElem.bytesPerIndex, bytesPerIndex: fElem.bytesPerIndex)
                let i2 = readIndex(fPtr, offset: idxBase + fElem.bytesPerIndex * 2, bytesPerIndex: fElem.bytesPerIndex)

                for vi in [i0, i1, i2] {
                    guard vi < vSrc.count else { continue }
                    var localV = SIMD3<Float>.zero
                    memcpy(&localV, vPtr.advanced(by: vi * vSrc.stride), MemoryLayout<SIMD3<Float>>.size)
                    let wp = tMat * SIMD4<Float>(localV.x, localV.y, localV.z, 1.0)
                    let worldPos = SIMD3<Float>(wp.x, wp.y, wp.z)

                    var localN = SIMD3<Float>(0, 1, 0)
                    if vi < nSrc.count {
                        memcpy(&localN, nPtr.advanced(by: vi * nSrc.stride), MemoryLayout<SIMD3<Float>>.size)
                    }
                    let wn4 = tMat * SIMD4<Float>(localN.x, localN.y, localN.z, 0)
                    let worldN = simd_normalize(SIMD3<Float>(wn4.x, wn4.y, wn4.z))
                    let conf = grid.localConfidence(near: worldPos)
                    out.append((
                        SIMD4<Float>(worldPos.x, worldPos.y, worldPos.z, conf),
                        SIMD4<Float>(worldN.x, worldN.y, worldN.z, 0)
                    ))
                }
            }
        }
        return out
    }

    nonisolated private func readIndex(_ ptr: UnsafeMutableRawPointer, offset: Int, bytesPerIndex: Int) -> Int {
        if bytesPerIndex == 2 {
            var val: UInt16 = 0
            memcpy(&val, ptr.advanced(by: offset), 2)
            return Int(val)
        } else {
            var val: UInt32 = 0
            memcpy(&val, ptr.advanced(by: offset), 4)
            return Int(val)
        }
    }

    nonisolated private func evaluateDistance(_ depth: Float?, mode: ScanMode, heal: HealRegion?) -> DistanceCoachingStatus {
        guard let depth else { return .unknown }
        let range = heal != nil ? Float(0.28)...Float(0.95) : mode.optimalDistanceRange
        if depth < range.lowerBound { return .tooClose }
        if depth > range.upperBound { return .tooFar }
        return .optimal
    }

    nonisolated private func describeTracking(_ state: ARCamera.TrackingState, hasHeal: Bool) -> (String, Bool, Bool, Bool) {
        switch state {
        case .normal:
            return (hasHeal ? "Relocalized" : "Tracking locked", true, false, true)
        case .limited(let reason):
            switch reason {
            case .relocalizing:
                return ("Aim at familiar part of scan…", false, true, false)
            case .excessiveMotion:
                return ("Slow down — moving too fast", false, true, false)
            case .insufficientFeatures:
                return ("Low light / sparse features — pan slowly", false, true, false)
            case .initializing:
                return ("Initializing LiDAR…", false, true, false)
            @unknown default:
                return ("Stabilizing tracking…", false, true, false)
            }
        case .notAvailable:
            return ("Starting sensor…", false, true, false)
        }
    }

    nonisolated private func buildGuidanceHint(
        isRecording: Bool,
        trackingNormal: Bool,
        relocalized: Bool,
        hasHeal: Bool,
        isDark: Bool,
        speedStatus: SpeedCoachingStatus,
        distanceStatus: DistanceCoachingStatus,
        unscannedRatio: Float,
        roughRatio: Float,
        studioRatio: Float,
        unscannedDir: SIMD2<Float>,
        overallCov: Float
    ) -> (hint: String, icon: String) {
        if hasHeal && !relocalized {
            return ("Aim at a familiar angle to align patch", "scope")
        }
        if !trackingNormal {
            return (
                isDark ? "Pan slowly · needs slight ambient light for 3D tracking" : "Move gently to lock tracking",
                "exclamationmark.triangle"
            )
        }
        if !isRecording {
            return (
                isDark ? "Camera off · Tap shutter to record in dark" : "Blue = unscanned · Tap shutter to start",
                isDark ? "moon.fill" : "camera.viewfinder"
            )
        }
        if speedStatus == .tooFast {
            return ("Slow down — steady sweeps sharpen mesh & UV photo", "tortoise")
        }
        switch distanceStatus {
        case .tooClose: return ("Step back slightly for wider tracking", "arrow.down.backward.and.arrow.up.forward")
        case .tooFar: return ("Move closer for sharper LiDAR detail", "arrow.up.forward.and.arrow.down.backward")
        case .optimal, .unknown: break
        }
        if hasHeal {
            return ("Sweep slowly over red/blue inside the green sphere", "bandage")
        }
        if simd_length(unscannedDir) > 0.25 {
            if abs(unscannedDir.x) > abs(unscannedDir.y) {
                return unscannedDir.x > 0
                    ? ("Pan right to cover missed & rough zones", "arrow.right")
                    : ("Pan left to cover missed & rough zones", "arrow.left")
            } else {
                return unscannedDir.y > 0
                    ? ("Tilt down to fill lower edges", "arrow.down")
                    : ("Tilt up to fill upper surfaces", "arrow.up")
            }
        }
        if roughRatio > 0.28 {
            return ("Re-sweep red/amber areas slowly to boost to Studio grade", "paintbrush")
        }
        if (studioRatio > 0.78 && unscannedRatio < 0.10) || overallCov >= 0.88 {
            return ("Studio quality achieved — tap Done when ready", "checkmark.seal.fill")
        }
        return ("Orbit smoothly until overlay clears to clean photo", "arrow.triangle.2.circlepath")
    }
}
