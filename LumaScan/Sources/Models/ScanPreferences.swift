import Combine
import Foundation
import SwiftUI

enum DetailPreset: String, CaseIterable, Identifiable {
    case fast = "Fast"
    case balanced = "Balanced"
    case ultra = "Ultra"

    var id: String { rawValue }

    var objectVoxelSize: Float {
        switch self {
        case .fast: return 0.008
        case .balanced: return 0.006
        case .ultra: return 0.005
        }
    }

    var roomVoxelSize: Float {
        switch self {
        case .fast: return 0.022
        case .balanced: return 0.016
        case .ultra: return 0.012
        }
    }

    var nightVoxelSize: Float {
        switch self {
        case .fast: return 0.018
        case .balanced: return 0.014
        case .ultra: return 0.010
        }
    }

    var targetMaxTriangles: Int {
        switch self {
        case .fast: return 70_000
        case .balanced: return 125_000
        case .ultra: return 200_000
        }
    }

    var maxGeometricError: Float {
        switch self {
        case .fast: return 0.0030
        case .balanced: return 0.0016
        case .ultra: return 0.0009
        }
    }
}

enum TextureQualityPreset: String, CaseIterable, Identifiable {
    case standard1K = "1K Fast"
    case high2K = "2K Photo"

    var id: String { rawValue }

    var atlasSize: Int {
        switch self {
        case .standard1K: return 1024
        case .high2K: return 2048
        }
    }

    var maxKeyframes: Int {
        switch self {
        case .standard1K: return 44
        case .high2K: return 72
        }
    }

    var maxKeyframeDimension: Int {
        switch self {
        case .standard1K: return 1080
        case .high2K: return 1440
        }
    }
}

enum ObjectCaptureEngine: String, CaseIterable, Identifiable {
    case studioPhotogrammetry = "Studio 3D"
    case fastLiDAR = "Fast LiDAR"

    var id: String { rawValue }
}

@MainActor
final class ScanPreferences: ObservableObject {
    private let defaults: UserDefaults

    @Published var defaultMode: ScanMode {
        didSet { defaults.set(defaultMode.rawValue, forKey: Keys.defaultMode) }
    }
    @Published var objectEngine: ObjectCaptureEngine {
        didSet { defaults.set(objectEngine.rawValue, forKey: Keys.objectEngine) }
    }
    @Published var detailPreset: DetailPreset {
        didSet { defaults.set(detailPreset.rawValue, forKey: Keys.detailPreset) }
    }
    @Published var texturePreset: TextureQualityPreset {
        didSet { defaults.set(texturePreset.rawValue, forKey: Keys.texturePreset) }
    }
    @Published var maxRangeMeters: Float {
        didSet { defaults.set(maxRangeMeters, forKey: Keys.maxRangeMeters) }
    }
    @Published var defaultOverlay: LiveOverlayMode {
        didSet { defaults.set(defaultOverlay.rawValue, forKey: Keys.defaultOverlay) }
    }
    @Published var nightPalette: NightPalette {
        didSet { defaults.set(nightPalette.rawValue, forKey: Keys.nightPalette) }
    }
    @Published var hapticsEnabled: Bool {
        didSet { defaults.set(hapticsEnabled, forKey: Keys.hapticsEnabled) }
    }

    private enum Keys {
        static let defaultMode = "luma.pref.defaultMode"
        static let objectEngine = "luma.pref.objectEngine"
        static let detailPreset = "luma.pref.detailPreset"
        static let texturePreset = "luma.pref.texturePreset"
        static let maxRangeMeters = "luma.pref.maxRangeMeters"
        static let defaultOverlay = "luma.pref.defaultOverlay"
        static let nightPalette = "luma.pref.nightPalette"
        static let hapticsEnabled = "luma.pref.hapticsEnabled"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.defaultMode = ScanMode(rawValue: defaults.string(forKey: Keys.defaultMode) ?? "") ?? .object
        self.objectEngine = ObjectCaptureEngine(rawValue: defaults.string(forKey: Keys.objectEngine) ?? "") ?? .studioPhotogrammetry
        self.detailPreset = DetailPreset(rawValue: defaults.string(forKey: Keys.detailPreset) ?? "") ?? .balanced
        self.texturePreset = TextureQualityPreset(rawValue: defaults.string(forKey: Keys.texturePreset) ?? "") ?? .high2K
        let storedRange = defaults.object(forKey: Keys.maxRangeMeters) as? Float ?? 3.2
        self.maxRangeMeters = min(5.0, max(1.2, storedRange))
        self.defaultOverlay = LiveOverlayMode(rawValue: defaults.string(forKey: Keys.defaultOverlay) ?? "") ?? .qualityMap
        self.nightPalette = NightPalette(rawValue: defaults.string(forKey: Keys.nightPalette) ?? "") ?? .phosphor
        self.hapticsEnabled = defaults.object(forKey: Keys.hapticsEnabled) as? Bool ?? true
    }

    func voxelSize(for mode: ScanMode) -> Float {
        switch mode {
        case .object: return detailPreset.objectVoxelSize
        case .space: return detailPreset.roomVoxelSize
        case .night: return detailPreset.nightVoxelSize
        }
    }

    func effectiveMaxDepth(for mode: ScanMode) -> Float {
        switch mode {
        case .object: return min(maxRangeMeters, 3.0)
        case .space, .night: return maxRangeMeters
        }
    }
}
