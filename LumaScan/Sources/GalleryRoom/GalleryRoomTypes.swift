import Foundation
import simd

struct GalleryWall: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var label: String
    var start2D: SIMD2<Float>   // XZ floor-plan start point in meters
    var end2D: SIMD2<Float>     // XZ floor-plan end point in meters
    var heightMeters: Float
    var thicknessMeters: Float = 0.08

    var lengthMeters: Float {
        simd_length(end2D - start2D)
    }

    var center2D: SIMD2<Float> {
        (start2D + end2D) * 0.5
    }

    /// Unit 2D direction from `start2D` to `end2D`.
    var tangent2D: SIMD2<Float> {
        let d = end2D - start2D
        let len = simd_length(d)
        guard len > 1e-4 else { return SIMD2<Float>(1, 0) }
        return d / len
    }

    /// Inward unit normal pointing into the room (`(-tz, tx)` in XZ plane for clockwise boundary).
    var inwardNormal2D: SIMD2<Float> {
        let t = tangent2D
        return SIMD2<Float>(-t.y, t.x)
    }
}

struct GalleryPlacedArt: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var wallID: UUID
    var title: String
    var photoID: UUID
    var horizontalOffsetMeters: Float // From wall's start2D along wall length
    var centerHeightMeters: Float     // Height above floor (default 1.45m / 57")
    var widthMeters: Float
    var heightMeters: Float
    var frameStyleRaw: String
}

enum GalleryObstructionKind: String, Codable, CaseIterable, Sendable {
    case table
    case seat
    case cabinet
    case surface
}

struct GalleryObstruction: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var label: String
    var kind: GalleryObstructionKind
    var center2D: SIMD2<Float>
    var widthMeters: Float
    var depthMeters: Float
    var heightMeters: Float
    var yawRadians: Float
}

struct GallerySpace: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    var createdAt: Date
    var floorY: Float
    var ceilingHeightMeters: Float
    var walls: [GalleryWall]
    var artworks: [GalleryPlacedArt]
    var obstructions: [GalleryObstruction]

    init(
        id: UUID,
        name: String,
        createdAt: Date,
        floorY: Float,
        ceilingHeightMeters: Float,
        walls: [GalleryWall],
        artworks: [GalleryPlacedArt],
        obstructions: [GalleryObstruction] = []
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.floorY = floorY
        self.ceilingHeightMeters = ceilingHeightMeters
        self.walls = walls
        self.artworks = artworks
        self.obstructions = obstructions
    }

    enum CodingKeys: String, CodingKey {
        case id, name, createdAt, floorY, ceilingHeightMeters, walls, artworks, obstructions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.createdAt = try c.decode(Date.self, forKey: .createdAt)
        self.floorY = try c.decode(Float.self, forKey: .floorY)
        self.ceilingHeightMeters = try c.decode(Float.self, forKey: .ceilingHeightMeters)
        self.walls = try c.decode([GalleryWall].self, forKey: .walls)
        self.artworks = try c.decode([GalleryPlacedArt].self, forKey: .artworks)
        self.obstructions = try c.decodeIfPresent([GalleryObstruction].self, forKey: .obstructions) ?? []
    }

    var boundingWidthMeters: Float {
        let xs = walls.flatMap { [$0.start2D.x, $0.end2D.x] }
        guard let minX = xs.min(), let maxX = xs.max() else { return 0 }
        return max(0, maxX - minX)
    }

    var boundingLengthMeters: Float {
        let zs = walls.flatMap { [$0.start2D.y, $0.end2D.y] }
        guard let minZ = zs.min(), let maxZ = zs.max() else { return 0 }
        return max(0, maxZ - minZ)
    }

    var floorAreaSqMeters: Float {
        boundingWidthMeters * boundingLengthMeters
    }

    var totalWallLengthMeters: Float {
        walls.reduce(0) { $0 + $1.lengthMeters }
    }
}
