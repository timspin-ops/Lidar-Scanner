import Foundation
import simd

enum MeasurementUnit: String, CaseIterable, Identifiable, Sendable {
    case metric = "Metric"
    case imperial = "Imperial"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .metric: return "cm / m"
        case .imperial: return "ft / in"
        }
    }

    func formatLength(_ meters: Float) -> String {
        let m = max(0, meters)
        switch self {
        case .metric:
            if m < 1.0 {
                return String(format: "%.1f cm", m * 100.0)
            } else {
                return String(format: "%.2f m", m)
            }
        case .imperial:
            let totalInches = m * 39.370079
            if totalInches < 12.0 {
                return String(format: "%.1f in", totalInches)
            } else {
                var feet = Int(totalInches / 12.0)
                var inches = Int((totalInches - Float(feet * 12)).rounded())
                if inches == 12 {
                    feet += 1
                    inches = 0
                }
                return "\(feet)' \(inches)\""
            }
        }
    }

    func formatArea(_ sqMeters: Float) -> String {
        let area = max(0, sqMeters)
        switch self {
        case .metric:
            return String(format: "%.2f m²", area)
        case .imperial:
            return String(format: "%.1f ft²", area * 10.76391)
        }
    }

    func formatAngle(_ degrees: Float) -> String {
        String(format: "%.1f°", degrees)
    }
}

enum BlueprintViewStyle: String, CaseIterable, Identifiable, Sendable {
    case cameraAR = "Camera AR"
    case nightBlueprint = "3D Blueprint"

    var id: String { rawValue }
}

enum LiveTargetKind: String, Equatable, Sendable {
    case doorway = "DOORWAY"
    case door = "DOOR"
    case wall = "WALL"
    case stairs = "STAIRS"
    case table = "SURFACE"
    case window = "WINDOW"
    case object = "OBJECT"
    case surface = "PLANE"
}

struct LiveTargetMeasurement: Equatable, Sendable {
    var kind: LiveTargetKind
    var label: String
    var widthMeters: Float
    var heightMeters: Float
    var thicknessMeters: Float? = nil
    var areaSqMeters: Float
    var distanceMeters: Float
    var surfaceAngleDeg: Float
    var confidence: Float
    var cornerAnglesDeg: [Float] = [90, 90, 90, 90]
    var edgeLengthsMeters: [Float] = []
    var cornerScreenPoints: [SIMD2<Float>]
    var worldCenter: SIMD3<Float>
    var worldCorners: [SIMD3<Float>] = []

    var isSquare90: Bool {
        cornerAnglesDeg.count == 4 && cornerAnglesDeg.allSatisfy { abs($0 - 90.0) <= 3.5 }
    }
}

struct LockedBlueprintFeature: Identifiable, Equatable, Sendable {
    let id: UUID
    var measurement: LiveTargetMeasurement
    var projectedCorners: [SIMD2<Float>]
}

struct StairMeasurement: Equatable, Sendable {
    var stepCount: Int
    var avgRiserMeters: Float
    var avgTreadMeters: Float
    var totalRiseMeters: Float
    var totalRunMeters: Float
    var slopeAngleDeg: Float
    var widthMeters: Float?
    var screenPoints: [SIMD2<Float>]
}

struct CornerAngleMeasurement: Equatable, Sendable {
    var angleDegrees: Float
    var label: String
    var screenPoint: SIMD2<Float>
}

struct MeasuredPlaneInput: Sendable {
    let id: UUID
    let center: SIMD3<Float>
    let normal: SIMD3<Float>
    let extent: SIMD2<Float>
    let classification: UInt8
    let transform: simd_float4x4
}

struct PinnedPoint: Identifiable, Equatable, Sendable {
    let id: UUID
    let worldPosition: SIMD3<Float>
    var screenPosition: SIMD2<Float>?

    init(id: UUID = UUID(), worldPosition: SIMD3<Float>, screenPosition: SIMD2<Float>? = nil) {
        self.id = id
        self.worldPosition = worldPosition
        self.screenPosition = screenPosition
    }
}

struct PinnedSegment: Equatable, Sendable {
    let from: PinnedPoint
    let to: PinnedPoint
    let lengthMeters: Float
    let slopeDegrees: Float
}

struct PinnedVertexAngle: Equatable, Sendable {
    let vertex: PinnedPoint
    let prev: PinnedPoint
    let next: PinnedPoint
    let angleDegrees: Float
}

struct PinnedMeasurementSummary: Equatable, Sendable {
    var segments: [PinnedSegment]
    var vertexAngles: [PinnedVertexAngle]
    var totalLengthMeters: Float
    var polygonAreaSqMeters: Float?
    var isClosedPolygon: Bool
}
