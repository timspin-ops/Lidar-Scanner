import Foundation
import simd

struct CatalogWallSegment: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var label: String // "Wall A", "Wall B", ...
    var roomName: String
    var start2D: SIMD2<Float>
    var end2D: SIMD2<Float>
    var normal2D: SIMD2<Float>

    var center2D: SIMD2<Float> {
        (start2D + end2D) * 0.5
    }

    var lengthMeters: Float {
        simd_length(end2D - start2D)
    }
}

struct CatalogArtworkItem: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var title: String
    var artistOrNotes: String
    var roomName: String
    var wallLabel: String // e.g. "Wall A"
    var widthMeters: Float
    var heightMeters: Float
    var mapPosition2D: SIMD2<Float>?
    var captureQualityScore: Float
    var createdAt: Date
    var source: String // "Walk Scan", "Photos", "Camera"
}

struct ArtCatalogDocument: Codable, Equatable, Sendable {
    var items: [CatalogArtworkItem]
    var walls: [CatalogWallSegment]

    init(items: [CatalogArtworkItem] = [], walls: [CatalogWallSegment] = []) {
        self.items = items
        self.walls = walls
    }
}

enum CatalogExportPerPage: Int, CaseIterable, Identifiable, Sendable {
    case one = 1
    case two = 2
    case four = 4
    case six = 6

    var id: Int { rawValue }

    var title: String { "\(rawValue) / page" }

    var subtitle: String {
        switch self {
        case .one: return "Full portfolio plate"
        case .two: return "2 large plates"
        case .four: return "2×2 gallery grid"
        case .six: return "2×3 compact sheet"
        }
    }

    var columns: Int {
        switch self {
        case .one, .two: return 1
        case .four, .six: return 2
        }
    }

    var rows: Int {
        switch self {
        case .one: return 1
        case .two, .four: return 2
        case .six: return 3
        }
    }
}
