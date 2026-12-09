import Foundation
import UIKit
import simd

enum ArtMeasurementUnit: String, CaseIterable, Identifiable, Sendable {
    case inches = "Inches"
    case centimeters = "Centimeters"
    case feetInches = "Feet & In"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .inches: return "in"
        case .centimeters: return "cm"
        case .feetInches: return "ft/in"
        }
    }

    func formatLength(_ meters: Float) -> String {
        let m = max(0, meters)
        switch self {
        case .inches:
            let inches = m * 39.370079
            return String(format: "%.1f\"", inches)
        case .centimeters:
            let cm = m * 100.0
            if cm >= 100.0 {
                return String(format: "%.2f m", m)
            }
            return String(format: "%.1f cm", cm)
        case .feetInches:
            let totalInches = m * 39.370079
            if totalInches < 12.0 {
                return String(format: "%.1f\"", totalInches)
            }
            var feet = Int(totalInches / 12.0)
            var inches = Int((totalInches - Float(feet * 12)).rounded())
            if inches == 12 {
                feet += 1
                inches = 0
            }
            return "\(feet)' \(inches)\""
        }
    }

    func formatDimensions(width: Float, height: Float) -> String {
        switch self {
        case .inches:
            return String(format: "%.1f\" × %.1f\"", max(0, width) * 39.370079, max(0, height) * 39.370079)
        case .centimeters:
            return String(format: "%.1f × %.1f cm", max(0, width) * 100.0, max(0, height) * 100.0)
        case .feetInches:
            return "\(formatLength(width)) × \(formatLength(height))"
        }
    }

    func formatArea(_ sqMeters: Float) -> String {
        let area = max(0, sqMeters)
        switch self {
        case .inches:
            let sqIn = area * 1550.0031
            if sqIn < 1440.0 {
                return String(format: "%.0f in²", sqIn)
            }
            return String(format: "%.1f ft²", area * 10.76391)
        case .centimeters:
            let sqCm = area * 10000.0
            if sqCm < 10000.0 {
                return String(format: "%.0f cm²", sqCm)
            }
            return String(format: "%.2f m²", area)
        case .feetInches:
            return String(format: "%.1f ft²", area * 10.76391)
        }
    }
}

enum ArtFrameStyle: String, CaseIterable, Identifiable, Sendable {
    case frameless = "Canvas"
    case galleryBlack = "Black"
    case warmOak = "Oak"
    case museumMat = "White Mat"

    var id: String { rawValue }
}

enum ArtLabelPlacement: String, CaseIterable, Identifiable, Sendable {
    case outside = "Outside Art"
    case inside = "On Art"

    var id: String { rawValue }
}

enum ArtCountFilter: Int, CaseIterable, Identifiable, Sendable {
    case auto = 0
    case one = 1
    case two = 2
    case three = 3
    case four = 4
    case five = 5

    var id: Int { rawValue }

    var shortLabel: String {
        self == .auto ? "Auto" : "\(rawValue)"
    }
}

struct TrayPhoto: Identifiable, Equatable {
    let id: UUID
    let image: UIImage

    static func == (lhs: TrayPhoto, rhs: TrayPhoto) -> Bool {
        lhs.id == rhs.id
    }
}

struct ArtPhotoGroup: Identifiable, Equatable {
    let index: Int
    var id: Int { index }
    var name: String
    var photos: [TrayPhoto]

    var isEmpty: Bool {
        photos.isEmpty
    }
}

struct ArtworkGapMeasurement: Identifiable, Sendable {
    let id: String
    let gapMeters: Float
    let startScreen: SIMD2<Float>
    let endScreen: SIMD2<Float>
    let midScreen: SIMD2<Float>
}

enum StandardCanvasSize: String, CaseIterable, Identifiable, Sendable {
    case matchDetected = "Match"
    case size6x8 = "6×8\""
    case size8x10 = "8×10\""
    case size11x14 = "11×14\""
    case size16x20 = "16×20\""
    case size18x24 = "18×24\""
    case size24x36 = "24×36\""

    var id: String { rawValue }

    /// Standard physical dimensions in meters, oriented to match landscape vs portrait of the detected artwork.
    func dimensionsMeters(matchingAspectOf width: Float, height: Float) -> SIMD2<Float>? {
        let inchesPair: (Float, Float)?
        switch self {
        case .matchDetected: inchesPair = nil
        case .size6x8: inchesPair = (6, 8)
        case .size8x10: inchesPair = (8, 10)
        case .size11x14: inchesPair = (11, 14)
        case .size16x20: inchesPair = (16, 20)
        case .size18x24: inchesPair = (18, 24)
        case .size24x36: inchesPair = (24, 36)
        }
        guard let (shortIn, longIn) = inchesPair else { return nil }
        let meterPerInch: Float = 0.0254
        if width >= height {
            return SIMD2<Float>(longIn * meterPerInch, shortIn * meterPerInch)
        } else {
            return SIMD2<Float>(shortIn * meterPerInch, longIn * meterPerInch)
        }
    }
}

/// Normalized rectangle observation converted from Vision into top-left portrait viewport `[0, 1]` coordinates.
struct VisionRectInput: Sendable {
    let topLeft: SIMD2<Float>
    let topRight: SIMD2<Float>
    let bottomRight: SIMD2<Float>
    let bottomLeft: SIMD2<Float>
    let confidence: Float
}

struct DetectedArtwork: Identifiable, Equatable, Sendable {
    let id: UUID
    var indexLabel: String
    var worldCenter: SIMD3<Float>
    var worldNormal: SIMD3<Float>
    var worldCorners: [SIMD3<Float>] // [TL, TR, BR, BL]
    var screenCorners: [SIMD2<Float>] // Normalized [0, 1] portrait viewport
    var widthMeters: Float
    var heightMeters: Float
    var areaSqMeters: Float
    var distanceMeters: Float
    var confidence: Float
    var lastSeenTimestamp: TimeInterval
    var isLocked: Bool = false
    var hasReplacementArt: Bool = false
    var isPinnedByUser: Bool = false
    var assignedTrayPhotoID: UUID? = nil
    var frameStyle: ArtFrameStyle = .galleryBlack
    var sizePreset: StandardCanvasSize = .matchDetected
    var scaleMultiplier: Float = 1.0

    var displayWidthMeters: Float {
        let base = sizePreset.dimensionsMeters(matchingAspectOf: widthMeters, height: heightMeters)?.x ?? widthMeters
        return base * scaleMultiplier
    }

    var displayHeightMeters: Float {
        let base = sizePreset.dimensionsMeters(matchingAspectOf: widthMeters, height: heightMeters)?.y ?? heightMeters
        return base * scaleMultiplier
    }

    var displayAreaSqMeters: Float {
        displayWidthMeters * displayHeightMeters
    }
}
