import ARKit
import Combine
import Foundation
import SceneKit
import UIKit
import simd

private final class GalleryRoomScanBridge: @unchecked Sendable {
    let lock = NSLock()
    var latestPlanes: [UUID: MeasuredPlaneInput] = [:]
}

/// Captures architectural wall, floor, and ceiling planes (using LiDAR when available, or standard ARKit)
/// to construct a clean flat-plane 3D Gallery Room without bumpy mesh clutter.
@MainActor
final class GalleryRoomScanManager: NSObject, ObservableObject, ARSessionDelegate {
    @Published private(set) var detectedWallCount: Int = 0
    @Published private(set) var detectedObstructionCount: Int = 0
    @Published private(set) var estimatedWidthMeters: Float = 0
    @Published private(set) var estimatedLengthMeters: Float = 0
    @Published private(set) var estimatedCeilingMeters: Float = 2.65
    @Published private(set) var statusMessage: String = "Sweep camera slowly around the room walls"

    let arSession = ARSession()
    nonisolated private let bridge = GalleryRoomScanBridge()

    override init() {
        super.init()
        arSession.delegate = self
    }

    func start() {
        UIApplication.shared.isIdleTimerDisabled = true
        #if !targetEnvironment(simulator)
        guard ARWorldTrackingConfiguration.isSupported else {
            statusMessage = "ARKit room scanning is unavailable on this device"
            return
        }
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.vertical, .horizontal]
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            config.frameSemantics.insert(.smoothedSceneDepth)
        }
        arSession.run(config, options: [.resetTracking, .removeExistingAnchors])
        #else
        seedSimulatorPreviewPlanes()
        #endif
    }

    func stop() {
        UIApplication.shared.isIdleTimerDisabled = false
        arSession.pause()
    }

    func buildScannedGallerySpace(name: String) -> GallerySpace {
        bridge.lock.lock()
        let planes = Array(bridge.latestPlanes.values)
        bridge.lock.unlock()
        return GalleryRoomBuilder.buildCleanRoom(name: name, from: planes)
    }

    private func refreshSummary() {
        bridge.lock.lock()
        let planes = Array(bridge.latestPlanes.values)
        bridge.lock.unlock()

        let preview = GalleryRoomBuilder.buildCleanRoom(name: "Preview", from: planes)
        let wallPlanesCount = planes.filter { abs($0.normal.y) < 0.38 }.count
        if wallPlanesCount == 0 {
            detectedWallCount = 0
            detectedObstructionCount = 0
            estimatedWidthMeters = 0
            estimatedLengthMeters = 0
            statusMessage = "Pan smoothly across walls to lock room planes"
        } else {
            detectedWallCount = preview.walls.count
            detectedObstructionCount = preview.obstructions.count
            estimatedWidthMeters = preview.boundingWidthMeters
            estimatedLengthMeters = preview.boundingLengthMeters
            estimatedCeilingMeters = preview.ceilingHeightMeters
            let obsSuffix = preview.obstructions.isEmpty ? "" : " · \(preview.obstructions.count) furniture shape(s)"
            statusMessage = "\(preview.walls.count) clean flat walls ready\(obsSuffix) · tap Build Clean Room"
        }
    }

    private func seedSimulatorPreviewPlanes() {
        let floor = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(0, 0, 0),
            normal: SIMD3<Float>(0, 1, 0),
            extent: SIMD2<Float>(4.5, 3.8),
            classification: MeshSemanticClass.floor.rawValue,
            transform: matrix_identity_float4x4
        )
        let wallN = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(0, 1.35, -1.9),
            normal: SIMD3<Float>(0, 0, 1),
            extent: SIMD2<Float>(4.5, 2.7),
            classification: MeshSemanticClass.wall.rawValue,
            transform: matrix_identity_float4x4
        )
        let wallS = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(0, 1.35, 1.9),
            normal: SIMD3<Float>(0, 0, -1),
            extent: SIMD2<Float>(4.5, 2.7),
            classification: MeshSemanticClass.wall.rawValue,
            transform: matrix_identity_float4x4
        )
        let wallW = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(-2.25, 1.35, 0),
            normal: SIMD3<Float>(1, 0, 0),
            extent: SIMD2<Float>(3.8, 2.7),
            classification: MeshSemanticClass.wall.rawValue,
            transform: matrix_identity_float4x4
        )
        let wallE = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(2.25, 1.35, 0),
            normal: SIMD3<Float>(-1, 0, 0),
            extent: SIMD2<Float>(3.8, 2.7),
            classification: MeshSemanticClass.wall.rawValue,
            transform: matrix_identity_float4x4
        )

        bridge.lock.lock()
        for p in [floor, wallN, wallS, wallW, wallE] {
            bridge.latestPlanes[p.id] = p
        }
        bridge.lock.unlock()
        refreshSummary()
    }

    // MARK: - ARSessionDelegate

    nonisolated func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        handleAnchors(anchors)
    }

    nonisolated func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        handleAnchors(anchors)
    }

    nonisolated func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        let ids = anchors.map(\.identifier)
        bridge.lock.lock()
        for id in ids { bridge.latestPlanes.removeValue(forKey: id) }
        bridge.lock.unlock()
        Task { @MainActor [weak self] in
            self?.refreshSummary()
        }
    }

    nonisolated private func handleAnchors(_ anchors: [ARAnchor]) {
        var updates: [MeasuredPlaneInput] = []
        for a in anchors {
            if let plane = a as? ARPlaneAnchor {
                let c4 = plane.transform * SIMD4<Float>(plane.center.x, plane.center.y, plane.center.z, 1.0)
                let norm = simd_normalize(SIMD3<Float>(plane.transform.columns.1.x, plane.transform.columns.1.y, plane.transform.columns.1.z))
                let cls: UInt8
                switch plane.classification {
                case .floor:
                    cls = MeshSemanticClass.floor.rawValue
                case .ceiling:
                    cls = MeshSemanticClass.ceiling.rawValue
                case .table:
                    cls = MeshSemanticClass.table.rawValue
                case .seat:
                    cls = MeshSemanticClass.seat.rawValue
                case .door:
                    cls = MeshSemanticClass.door.rawValue
                case .window:
                    cls = MeshSemanticClass.window.rawValue
                case .wall:
                    cls = MeshSemanticClass.wall.rawValue
                default:
                    // Leave upward horizontal surfaces unclassified so tables/stools don't masquerade as the floor
                    if norm.y < -0.75 {
                        cls = MeshSemanticClass.ceiling.rawValue
                    } else if abs(norm.y) <= 0.75 {
                        cls = MeshSemanticClass.wall.rawValue
                    } else {
                        cls = MeshSemanticClass.none.rawValue
                    }
                }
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
        for u in updates { bridge.latestPlanes[u.id] = u }
        bridge.lock.unlock()

        Task { @MainActor [weak self] in
            self?.refreshSummary()
        }
    }
}
