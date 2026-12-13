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
    var artist: String
    var artworkDate: String
    var notes: String
    var roomName: String
    var wallLabel: String // e.g. "Wall A"
    var widthMeters: Float
    var heightMeters: Float
    var mapPosition2D: SIMD2<Float>?
    var captureQualityScore: Float
    var createdAt: Date
    var scannedAt: Date
    var source: String // "Walk Scan", "Photos", "Camera"

    var artistOrNotes: String {
        [artist, artworkDate, notes]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    init(
        id: UUID = UUID(),
        title: String,
        artist: String = "",
        artworkDate: String = "",
        notes: String = "",
        roomName: String,
        wallLabel: String,
        widthMeters: Float,
        heightMeters: Float,
        mapPosition2D: SIMD2<Float>? = nil,
        captureQualityScore: Float,
        createdAt: Date = Date(),
        scannedAt: Date? = nil,
        source: String
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.artworkDate = artworkDate
        self.notes = notes
        self.roomName = roomName
        self.wallLabel = wallLabel
        self.widthMeters = widthMeters
        self.heightMeters = heightMeters
        self.mapPosition2D = mapPosition2D
        self.captureQualityScore = captureQualityScore
        self.createdAt = createdAt
        self.scannedAt = scannedAt ?? createdAt
        self.source = source
    }

    enum CodingKeys: String, CodingKey {
        case id, title, artist, artworkDate, notes, artistOrNotes, roomName, wallLabel
        case widthMeters, heightMeters, mapPosition2D, captureQualityScore
        case createdAt, scannedAt, source
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.title = try c.decode(String.self, forKey: .title)
        let decodedArtist = try c.decodeIfPresent(String.self, forKey: .artist)
        let legacyNotes = try c.decodeIfPresent(String.self, forKey: .artistOrNotes) ?? ""
        self.artist = decodedArtist ?? legacyNotes
        self.artworkDate = try c.decodeIfPresent(String.self, forKey: .artworkDate) ?? ""
        self.notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        self.roomName = try c.decode(String.self, forKey: .roomName)
        self.wallLabel = try c.decode(String.self, forKey: .wallLabel)
        self.widthMeters = try c.decode(Float.self, forKey: .widthMeters)
        self.heightMeters = try c.decode(Float.self, forKey: .heightMeters)
        self.mapPosition2D = try c.decodeIfPresent(SIMD2<Float>.self, forKey: .mapPosition2D)
        self.captureQualityScore = try c.decodeIfPresent(Float.self, forKey: .captureQualityScore) ?? 0.8
        let created = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.createdAt = created
        self.scannedAt = try c.decodeIfPresent(Date.self, forKey: .scannedAt) ?? created
        self.source = try c.decodeIfPresent(String.self, forKey: .source) ?? "Walk Scan"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(artist, forKey: .artist)
        try c.encode(artworkDate, forKey: .artworkDate)
        try c.encode(notes, forKey: .notes)
        try c.encode(roomName, forKey: .roomName)
        try c.encode(wallLabel, forKey: .wallLabel)
        try c.encode(widthMeters, forKey: .widthMeters)
        try c.encode(heightMeters, forKey: .heightMeters)
        try c.encodeIfPresent(mapPosition2D, forKey: .mapPosition2D)
        try c.encode(captureQualityScore, forKey: .captureQualityScore)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(scannedAt, forKey: .scannedAt)
        try c.encode(source, forKey: .source)
    }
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
