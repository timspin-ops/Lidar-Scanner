import Foundation
import simd

// MARK: - Spatial Soundscape Modes

enum SoundscapeMode: String, CaseIterable, Identifiable {
    case motionSonification = "Motion"
    case multiLayer = "Layers"
    case theremin = "Theremin"
    case dualHandTheremin = "Dual Hand"
    case environmentalOrchestra = "Orchestra"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .motionSonification: return "MOTION"
        case .multiLayer: return "LAYERS"
        case .theremin: return "THEREMIN"
        case .dualHandTheremin: return "DUAL HAND"
        case .environmentalOrchestra: return "ORCHESTRA"
        }
    }

    var subtitle: String {
        switch self {
        case .motionSonification: return "Direct depth-delta motion & frequency sonification"
        case .multiLayer: return "5 spatial zones driving pads, strings, bass & particles"
        case .theremin: return "Single-hand aerial pitch & volume (auto-flips upside down)"
        case .dualHandTheremin: return "Two-hand expressive pitch, volume & timbre performance"
        case .environmentalOrchestra: return "Room objects & walls transformed into live instruments"
        }
    }

    var iconName: String {
        switch self {
        case .motionSonification: return "waveform.path.ecg"
        case .multiLayer: return "square.stack.3d.up.fill"
        case .theremin: return "hand.raised.fill"
        case .dualHandTheremin: return "hands.sparkles.fill"
        case .environmentalOrchestra: return "pianokeys"
        }
    }
}

enum SonificationStyle: String, CaseIterable, Identifiable {
    case rawReality = "Raw Reality"
    case musical = "Musical"

    var id: String { rawValue }

    var tagline: String {
        switch self {
        case .rawReality: return "Hear the scene — raw mathematical mapping, zero artistic filter"
        case .musical: return "Turn motion into music — smoothed, scale-tuned & spatialized"
        }
    }
}

// MARK: - Musical Scales & Pitch Mapping

enum MusicalScale: String, CaseIterable, Identifiable {
    case chromatic = "Chromatic"
    case pentatonic = "Pentatonic"
    case major = "Major"
    case minor = "Minor"
    case dorian = "Dorian"
    case lydian = "Lydian"
    case custom = "Custom"

    var id: String { rawValue }

    func intervals(customPitchClasses: Set<Int>) -> [Int] {
        switch self {
        case .chromatic:
            return Array(0...11)
        case .pentatonic:
            return [0, 2, 4, 7, 9]
        case .major:
            return [0, 2, 4, 5, 7, 9, 11]
        case .minor:
            return [0, 2, 3, 5, 7, 8, 10]
        case .dorian:
            return [0, 2, 3, 5, 7, 9, 10]
        case .lydian:
            return [0, 2, 4, 6, 7, 9, 11]
        case .custom:
            let cleaned = Set(customPitchClasses.map { (($0 % 12) + 12) % 12 })
            return cleaned.isEmpty ? [0] : cleaned.sorted()
        }
    }
}

enum MusicalPitchMapper {
    static let rootNoteNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

    /// Exponential pitch curve so equal physical distances produce equal musical intervals.
    static func exponentialFrequency(
        normalized: Float,
        minHz: Float = 65.4064,
        octaves: Float = 4.0
    ) -> Float {
        let clamped = max(0, min(1, normalized))
        return minHz * powf(2.0, clamped * octaves)
    }

    static func frequencyToMIDI(_ hz: Float) -> Float {
        let safeHz = max(16.0, hz)
        return 69.0 + 12.0 * log2f(safeHz / 440.0)
    }

    static func midiToFrequency(_ midi: Float) -> Float {
        440.0 * powf(2.0, (midi - 69.0) / 12.0)
    }

    /// Maps an arbitrary frequency to the nearest scale degree, blended by quantizeAmount (0...1).
    static func mapFrequency(
        _ rawHz: Float,
        scale: MusicalScale,
        rootSemitone: Int,
        customPitchClasses: Set<Int>,
        quantizeAmount: Float
    ) -> Float {
        let safeHz = max(24.0, min(4200.0, rawHz))
        let rawMIDI = frequencyToMIDI(safeHz)
        let q = max(0, min(1, quantizeAmount))
        if q <= 0.001 || scale == .chromatic && q < 0.5 {
            return safeHz
        }

        let intervals = scale.intervals(customPitchClasses: customPitchClasses)
        let root = ((rootSemitone % 12) + 12) % 12
        let centerOctave = Int(floor((rawMIDI - Float(root)) / 12.0))

        var bestMIDI = rawMIDI
        var bestDist = Float.greatestFiniteMagnitude

        for oct in (centerOctave - 1)...(centerOctave + 1) {
            for iv in intervals {
                let candidate = Float(oct * 12 + root + iv)
                let dist = abs(candidate - rawMIDI)
                if dist < bestDist {
                    bestDist = dist
                    bestMIDI = candidate
                }
            }
        }

        let blendedMIDI = rawMIDI + (bestMIDI - rawMIDI) * q
        return max(24.0, min(4200.0, midiToFrequency(blendedMIDI)))
    }

    /// Octaves sub-audible periodic room/hand motion (0.25...8 Hz) into audible pitch (110...880 Hz).
    static func frequencyFromPeriodicRate(
        _ motionHz: Float,
        scale: MusicalScale,
        rootSemitone: Int,
        customPitchClasses: Set<Int>,
        musical: Bool
    ) -> Float {
        guard motionHz > 0.08 else { return 0 }
        var audible = motionHz
        while audible < 110.0 {
            audible *= 2.0
        }
        while audible > 880.0 {
            audible *= 0.5
        }
        guard musical else { return audible }
        return mapFrequency(
            audible,
            scale: scale,
            rootSemitone: rootSemitone,
            customPitchClasses: customPitchClasses,
            quantizeAmount: 1.0
        )
    }

    static func noteName(for frequencyHz: Float) -> String {
        guard frequencyHz > 16.0 else { return "—" }
        let midi = Int(round(frequencyToMIDI(frequencyHz)))
        let pitchClass = ((midi % 12) + 12) % 12
        let octave = (midi / 12) - 1
        return "\(rootNoteNames[pitchClass])\(octave)"
    }
}

// MARK: - 10 Synth Engines

enum SynthEngineType: String, CaseIterable, Identifiable {
    case analogSynth = "Analog Synth"
    case fmSynth = "FM Synth"
    case wavetable = "Wavetable"
    case granularSynth = "Granular Synth"
    case ambientPad = "Ambient Pad"
    case choir = "Choir Engine"
    case bell = "Bell Engine"
    case drone = "Drone Engine"
    case physicalModeling = "Physical Modeling"
    case experimentalNoise = "Experimental Noise"

    var id: String { rawValue }

    var shortName: String {
        switch self {
        case .analogSynth: return "ANALOG"
        case .fmSynth: return "FM"
        case .wavetable: return "WAVETBL"
        case .granularSynth: return "GRANULAR"
        case .ambientPad: return "PAD"
        case .choir: return "CHOIR"
        case .bell: return "BELL"
        case .drone: return "DRONE"
        case .physicalModeling: return "STRING"
        case .experimentalNoise: return "NOISE"
        }
    }

    var iconName: String {
        switch self {
        case .analogSynth: return "waveform"
        case .fmSynth: return "sinewave"
        case .wavetable: return "square.grid.3x1.below.line.grid.1x2"
        case .granularSynth: return "sparkles"
        case .ambientPad: return "cloud.fill"
        case .choir: return "person.wave.2.fill"
        case .bell: return "bell.fill"
        case .drone: return "dot.radiowaves.left.and.right"
        case .physicalModeling: return "guitars.fill"
        case .experimentalNoise: return "bolt.horizontal.fill"
        }
    }
}

// MARK: - 10 Real-Time Audio Effects

enum AudioEffectID: String, CaseIterable, Identifiable {
    case reverb = "Reverb"
    case delay = "Delay"
    case chorus = "Chorus"
    case flanger = "Flanger"
    case phaser = "Phaser"
    case distortion = "Distortion"
    case bitcrush = "Bitcrush"
    case tapeSaturation = "Tape Sat"
    case autoPan = "Auto Pan"
    case spatialAudio = "Spatial 3D"

    var id: String { rawValue }
}

struct AudioEffectSlot: Equatable {
    var enabled: Bool
    var amount: Float
    var motionMod: Float

    init(enabled: Bool = false, amount: Float = 0.35, motionMod: Float = 0.5) {
        self.enabled = enabled
        self.amount = max(0, min(1, amount))
        self.motionMod = max(0, min(1, motionMod))
    }
}

/// Fixed-layout value type (zero heap allocations) so it can cross the audio lock safely.
struct AudioEffectsRack: Equatable {
    var reverb = AudioEffectSlot(enabled: true, amount: 0.42, motionMod: 0.45)
    var delay = AudioEffectSlot(enabled: true, amount: 0.30, motionMod: 0.40)
    var chorus = AudioEffectSlot(enabled: true, amount: 0.28, motionMod: 0.35)
    var flanger = AudioEffectSlot(enabled: false, amount: 0.25, motionMod: 0.50)
    var phaser = AudioEffectSlot(enabled: false, amount: 0.32, motionMod: 0.55)
    var distortion = AudioEffectSlot(enabled: false, amount: 0.22, motionMod: 0.60)
    var bitcrush = AudioEffectSlot(enabled: false, amount: 0.20, motionMod: 0.50)
    var tapeSaturation = AudioEffectSlot(enabled: true, amount: 0.30, motionMod: 0.35)
    var autoPan = AudioEffectSlot(enabled: true, amount: 0.26, motionMod: 0.65)
    var spatialAudio = AudioEffectSlot(enabled: true, amount: 0.80, motionMod: 0.50)

    static let musicalDefault = AudioEffectsRack()

    subscript(id: AudioEffectID) -> AudioEffectSlot {
        get {
            switch id {
            case .reverb: return reverb
            case .delay: return delay
            case .chorus: return chorus
            case .flanger: return flanger
            case .phaser: return phaser
            case .distortion: return distortion
            case .bitcrush: return bitcrush
            case .tapeSaturation: return tapeSaturation
            case .autoPan: return autoPan
            case .spatialAudio: return spatialAudio
            }
        }
        set {
            switch id {
            case .reverb: reverb = newValue
            case .delay: delay = newValue
            case .chorus: chorus = newValue
            case .flanger: flanger = newValue
            case .phaser: phaser = newValue
            case .distortion: distortion = newValue
            case .bitcrush: bitcrush = newValue
            case .tapeSaturation: tapeSaturation = newValue
            case .autoPan: autoPan = newValue
            case .spatialAudio: spatialAudio = newValue
            }
        }
    }
}

// MARK: - Multi-Layer & Environmental Orchestra Models

enum SpatialZone: String, CaseIterable, Identifiable {
    case left = "Left Room"
    case center = "Center"
    case right = "Right Room"
    case near = "Near Field"
    case far = "Far / Spark"

    var id: String { rawValue }

    var defaultPan: Float {
        switch self {
        case .left: return -0.78
        case .center: return 0.0
        case .right: return 0.78
        case .near: return -0.22
        case .far: return 0.22
        }
    }

    var normalizedAnchor: SIMD2<Float> {
        switch self {
        case .left: return SIMD2<Float>(0.18, 0.52)
        case .center: return SIMD2<Float>(0.50, 0.48)
        case .right: return SIMD2<Float>(0.82, 0.52)
        case .near: return SIMD2<Float>(0.35, 0.72)
        case .far: return SIMD2<Float>(0.65, 0.30)
        }
    }
}

struct SoundscapeLayerConfig: Identifiable, Equatable {
    let id: Int
    var name: String
    var zone: SpatialZone
    var engine: SynthEngineType
    var enabled: Bool
    var volume: Float
    var octaveOffset: Int

    static let defaultLayers: [SoundscapeLayerConfig] = [
        SoundscapeLayerConfig(id: 0, name: "Deep Evolving Pads", zone: .left, engine: .ambientPad, enabled: true, volume: 0.72, octaveOffset: -1),
        SoundscapeLayerConfig(id: 1, name: "Sparkling Textures", zone: .right, engine: .granularSynth, enabled: true, volume: 0.65, octaveOffset: 1),
        SoundscapeLayerConfig(id: 2, name: "Physical Strings", zone: .center, engine: .physicalModeling, enabled: true, volume: 0.76, octaveOffset: 0),
        SoundscapeLayerConfig(id: 3, name: "Bass Drones", zone: .near, engine: .drone, enabled: true, volume: 0.68, octaveOffset: -2),
        SoundscapeLayerConfig(id: 4, name: "Percussive Particles", zone: .far, engine: .bell, enabled: true, volume: 0.62, octaveOffset: 1)
    ]
}

enum OrchestraRole: String, CaseIterable, Identifiable {
    case wall = "Wall"
    case chair = "Chair"
    case person = "Person"
    case desk = "Desk"
    case floor = "Floor"
    case object = "Object"

    var id: String { rawValue }

    var instrumentLabel: String {
        switch self {
        case .wall: return "Ambient Pad"
        case .chair: return "Warm Bass"
        case .person: return "Lead Choir"
        case .desk: return "Bell Tones"
        case .floor: return "Sub Drone"
        case .object: return "Plucked Strings"
        }
    }

    var defaultEngine: SynthEngineType {
        switch self {
        case .wall: return .ambientPad
        case .chair: return .analogSynth
        case .person: return .choir
        case .desk: return .bell
        case .floor: return .drone
        case .object: return .physicalModeling
        }
    }

    var baseFrequencyHz: Float {
        switch self {
        case .wall: return 196.00      // G3
        case .chair: return 98.00      // G2
        case .person: return 392.00    // G4
        case .desk: return 523.25      // C5
        case .floor: return 65.41      // C2
        case .object: return 293.66    // D4
        }
    }
}

struct OrchestraVoiceTelemetry: Identifiable, Equatable {
    let id: String
    let role: OrchestraRole
    let label: String
    let screenPosition: SIMD2<Float>
    let azimuth: Float
    let distanceMeters: Float
    let energy: Float
    let frequencyHz: Float
}

// MARK: - Telemetry & Analysis Snapshots

struct TrackedHandState: Equatable {
    var detected: Bool = false
    var screenPosition: SIMD2<Float> = SIMD2<Float>(0.5, 0.5)
    var distanceMeters: Float = 0.65
    var heightNormalized: Float = 0.5
    var velocity: Float = 0
    var acceleration: Float = 0
    var pinchOpenness: Float = 0.5
}

struct HandTrackingSnapshot: Equatable {
    var primaryHand = TrackedHandState()
    var secondaryHand = TrackedHandState()
    var handCount: Int = 0
    var usedDepthFallback: Bool = false
}

struct ZoneMotionMetrics: Equatable {
    var energy: Float = 0
    var proximityMeters: Float = 1.8
    var velocity: Float = 0
    var centroid: SIMD2<Float> = SIMD2<Float>(0.5, 0.5)
}

struct MotionAnalysisSnapshot: Equatable {
    static let gridWidth = 32
    static let gridHeight = 24

    var motionMagnitude: Float = 0
    var rawMagnitude: Float = 0
    var motionSpeed: Float = 0
    var motionAcceleration: Float = 0
    var motionDirection: SIMD2<Float> = .zero
    var approachVelocity: Float = 0
    var motionSmoothness: Float = 1.0
    var proximityMeters: Float = 1.6
    var harmonicComplexity: Float = 0.2
    var dominantMotionHz: Float = 0
    var periodicityConfidence: Float = 0
    var zones: [SpatialZone: ZoneMotionMetrics] = [:]
    var heatmapWidth: Int = gridWidth
    var heatmapHeight: Int = gridHeight
    var heatmap: [Float] = Array(repeating: 0, count: gridWidth * gridHeight)
}
