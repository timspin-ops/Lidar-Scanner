import Foundation
import simd

/// Scanning preset optimized for isolated objects, full rooms/spaces, or dark/night vision.
enum ScanMode: String, Codable, CaseIterable, Identifiable {
    case object
    case space
    case night

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .object: return "OBJECT"
        case .space: return "ROOM"
        case .night: return "NIGHT"
        }
    }

    var displayName: String {
        switch self {
        case .object: return "Object Scan"
        case .space: return "Room / Space"
        case .night: return "Night Vision"
        }
    }

    var subtitle: String {
        switch self {
        case .object: return "8mm TSDF detail, 2K UV atlas & 360° guide"
        case .space: return "15mm TSDF mapping, adaptive walls & full coverage"
        case .night: return "Camera-off LiDAR night vision & dark 3D scan"
        }
    }

    var voxelSizeMeters: Float {
        switch self {
        case .object: return 0.008
        case .space: return 0.016
        case .night: return 0.014
        }
    }

    var maxDepthMeters: Float {
        switch self {
        case .object: return 2.6
        case .space: return 4.6
        case .night: return 4.6
        }
    }

    var optimalDistanceRange: ClosedRange<Float> {
        switch self {
        case .object: return 0.35...1.60
        case .space: return 0.50...3.40
        case .night: return 0.40...3.80
        }
    }
}

enum NightPalette: String, CaseIterable, Identifiable {
    case phosphor = "Phosphor"
    case sonar = "Sonar"
    case thermal = "Thermal"

    var id: String { rawValue }

    var shaderIndex: Float {
        switch self {
        case .phosphor: return 0
        case .sonar: return 1
        case .thermal: return 2
        }
    }
}

enum NightSubMode: String, CaseIterable, Identifiable {
    case liveVision = "Live Vision"
    case darkScan = "Dark 3D"

    var id: String { rawValue }
}

/// Mirrors ARMeshClassification raw values plus synthetic healedPatch class.
enum MeshSemanticClass: UInt8, Codable, CaseIterable {
    case none = 0
    case wall = 1
    case floor = 2
    case ceiling = 3
    case table = 4
    case seat = 5
    case window = 6
    case door = 7
    case healedPatch = 250

    var displayName: String {
        switch self {
        case .none: return "Object / Unclassified"
        case .wall: return "Wall"
        case .floor: return "Floor"
        case .ceiling: return "Ceiling"
        case .table: return "Table / Surface"
        case .seat: return "Seat"
        case .window: return "Window"
        case .door: return "Door"
        case .healedPatch: return "Healed Cut / Patch"
        }
    }
}

struct ScanMetadata: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var createdAt: Date
    var updatedAt: Date
    var mode: ScanMode
    var vertexCount: Int
    var triangleCount: Int
    var pointCount: Int
    var coverageScore: Float
    var boundingBoxMin: SIMD3<Float>
    var boundingBoxMax: SIMD3<Float>
    var targetAnchorPosition: SIMD3<Float>?
    var isIsolated: Bool
    var hasHealedCuts: Bool
    var healPassCount: Int
    var hasWorldMap: Bool
    var hasTextureAtlas: Bool?
    var isDarkScan: Bool?
    var hasNativeUSDZ: Bool? = nil
    var captureEngine: String? = nil

    var dimensionsMeters: SIMD3<Float> {
        SIMD3<Float>(
            max(0, boundingBoxMax.x - boundingBoxMin.x),
            max(0, boundingBoxMax.y - boundingBoxMin.y),
            max(0, boundingBoxMax.z - boundingBoxMin.z)
        )
    }

    var formattedDimensions: String {
        let d = dimensionsMeters * 100.0
        return String(format: "%.0f × %.0f × %.0f cm", d.x, d.y, d.z)
    }
}

struct DetectedPlane: Codable, Equatable {
    let center: SIMD3<Float>
    let normal: SIMD3<Float>
    let extent: SIMD2<Float>
    let classification: UInt8
    /// Column-major 4x4 plane transform in world coordinates.
    let transformMatrix: [Float]

    var simdTransform: simd_float4x4 {
        guard transformMatrix.count == 16 else { return matrix_identity_float4x4 }
        return simd_float4x4(
            SIMD4<Float>(transformMatrix[0], transformMatrix[1], transformMatrix[2], transformMatrix[3]),
            SIMD4<Float>(transformMatrix[4], transformMatrix[5], transformMatrix[6], transformMatrix[7]),
            SIMD4<Float>(transformMatrix[8], transformMatrix[9], transformMatrix[10], transformMatrix[11]),
            SIMD4<Float>(transformMatrix[12], transformMatrix[13], transformMatrix[14], transformMatrix[15])
        )
    }
}

struct KeyframeRecord: Codable, Identifiable {
    let id: UUID
    let imageFilename: String
    let timestamp: TimeInterval
    /// Column-major 4x4 camera transform in world coordinates.
    let transformMatrix: [Float]
    /// Column-major 3x3 camera intrinsics matrix.
    let intrinsics: [Float]
    let imageWidth: Int
    let imageHeight: Int
    let sharpnessScore: Float
    let cameraPosition: [Float]
    var depthFilename: String?
    var depthWidth: Int?
    var depthHeight: Int?

    var simdTransform: simd_float4x4 {
        guard transformMatrix.count == 16 else { return matrix_identity_float4x4 }
        return simd_float4x4(
            SIMD4<Float>(transformMatrix[0], transformMatrix[1], transformMatrix[2], transformMatrix[3]),
            SIMD4<Float>(transformMatrix[4], transformMatrix[5], transformMatrix[6], transformMatrix[7]),
            SIMD4<Float>(transformMatrix[8], transformMatrix[9], transformMatrix[10], transformMatrix[11]),
            SIMD4<Float>(transformMatrix[12], transformMatrix[13], transformMatrix[14], transformMatrix[15])
        )
    }

    var simdIntrinsics: simd_float3x3 {
        guard intrinsics.count == 9 else { return matrix_identity_float3x3 }
        return simd_float3x3(
            SIMD3<Float>(intrinsics[0], intrinsics[1], intrinsics[2]),
            SIMD3<Float>(intrinsics[3], intrinsics[4], intrinsics[5]),
            SIMD3<Float>(intrinsics[6], intrinsics[7], intrinsics[8])
        )
    }

    var simdPosition: SIMD3<Float> {
        guard cameraPosition.count == 3 else { return .zero }
        return SIMD3<Float>(cameraPosition[0], cameraPosition[1], cameraPosition[2])
    }

    static func flatten(_ m: simd_float4x4) -> [Float] {
        [
            m.columns.0.x, m.columns.0.y, m.columns.0.z, m.columns.0.w,
            m.columns.1.x, m.columns.1.y, m.columns.1.z, m.columns.1.w,
            m.columns.2.x, m.columns.2.y, m.columns.2.z, m.columns.2.w,
            m.columns.3.x, m.columns.3.y, m.columns.3.z, m.columns.3.w
        ]
    }

    static func flatten(_ m: simd_float3x3) -> [Float] {
        [
            m.columns.0.x, m.columns.0.y, m.columns.0.z,
            m.columns.1.x, m.columns.1.y, m.columns.1.z,
            m.columns.2.x, m.columns.2.y, m.columns.2.z
        ]
    }
}

struct HealRegion: Codable, Equatable {
    var center: SIMD3<Float>
    var radius: Float
    var createdAt: Date

    init(center: SIMD3<Float>, radius: Float = 0.22, createdAt: Date = Date()) {
        self.center = center
        self.radius = radius
        self.createdAt = createdAt
    }
}

enum DistanceCoachingStatus: String, Equatable {
    case unknown
    case tooClose
    case optimal
    case tooFar
}

enum SpeedCoachingStatus: String, Equatable {
    case good
    case tooFast
}

enum LiveOverlayMode: String, CaseIterable, Identifiable {
    case qualityMap = "Quality"
    case unscannedMask = "Blueprint"
    case wireframe = "Mesh"
    case clean = "Clean"

    var id: String { rawValue }

    var shaderIndex: Float {
        switch self {
        case .qualityMap: return 0
        case .unscannedMask: return 1
        case .wireframe: return 2
        case .clean: return 3
        }
    }
}

struct ScanCoachingState: Equatable {
    var trackingMessage: String = "Aim at surface"
    var isTrackingNormal: Bool = false
    var isTrackingLimited: Bool = false
    var distanceMeters: Float? = nil
    var distanceStatus: DistanceCoachingStatus = .unknown
    var speedStatus: SpeedCoachingStatus = .good
    /// 12 azimuth sectors (30 degrees each), values 0...1
    var sectorCoverage: [Float] = Array(repeating: 0, count: 12)
    /// 3 elevation bands (low, eye-level, high), values 0...1
    var elevationCoverage: [Float] = Array(repeating: 0, count: 3)
    var overallCoverage: Float = 0
    var coveragePercent: Float = 0
    var unscannedRatio: Float = 1.0
    var roughRatio: Float = 0
    var studioRatio: Float = 0
    var qualityScore: Float = 0
    var unscannedDirection: SIMD2<Float> = .zero
    var pointCount: Int = 0
    var meshTriangleCount: Int = 0
    var voxelCount: Int = 0
    var voxelResolutionMM: Int = 8
    var keyframeCount: Int = 0
    var guidanceIcon: String = "viewfinder"
    var guidanceHint: String = "Blue = unscanned · Sweep smoothly until clear"
}

enum ScanViewRenderMode: String, CaseIterable, Identifiable {
    case textured = "Textured"
    case clay = "Clay"
    case wireframe = "Wire"
    case pointCloud = "Points"
    case qualityHeatmap = "Quality"

    var id: String { rawValue }
}

enum ExportFormat: String, CaseIterable, Identifiable {
    case usdz = "USDZ (Apple AR)"
    case obj = "OBJ + Texture"
    case stl = "STL (3D Print)"
    case ply = "PLY (Point Cloud)"

    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .usdz: return "usdz"
        case .obj: return "obj"
        case .stl: return "stl"
        case .ply: return "ply"
        }
    }

    var subtitle: String {
        switch self {
        case .usdz: return "Embedded 2K texture for iPhone AR Quick Look"
        case .obj: return "Mesh with UV atlas & MTL for Blender / Maya"
        case .stl: return "Watertight geometry in mm for 3D slicing"
        case .ply: return "Full RGB colored LiDAR point cloud"
        }
    }
}
