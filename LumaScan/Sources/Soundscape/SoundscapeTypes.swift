import Foundation
import simd

// MARK: - Spatial Soundscape Modes

enum SoundscapeMode: String, CaseIterable, Identifiable, Sendable {
    case motionSonification = "Motion"
    case multiLayer = "Layers"
    case theremin = "Theremin"
    case dualHandTheremin = "Dual Hand"
    case environmentalOrchestra = "Orchestra"
    case expression = "Expression"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .motionSonification: return "MOTION"
        case .multiLayer: return "LAYERS"
        case .theremin: return "THEREMIN"
        case .dualHandTheremin: return "4-HAND"
        case .environmentalOrchestra: return "ORCHESTRA"
        case .expression: return "EXPRESS"
        }
    }

    var subtitle: String {
        switch self {
        case .motionSonification: return "Motion speed & energy turned into evolving multi-layer sound"
        case .multiLayer: return "5 spatial zones driving pads, strings, bass & particles"
        case .theremin: return "Close-range 1 ft aerial pitch & volume (auto-flips upside down)"
        case .dualHandTheremin: return "Auto-detect 1–4 hands on TrueDepth/LiDAR driving 4 sweeping channels"
        case .environmentalOrchestra: return "Conduct walls, furniture & people like a living orchestra"
        case .expression: return "TrueDepth face & body expression into evolving ambient music"
        }
    }

    var iconName: String {
        switch self {
        case .motionSonification: return "waveform.path.ecg"
        case .multiLayer: return "square.stack.3d.up.fill"
        case .theremin: return "hand.raised.fill"
        case .dualHandTheremin: return "hands.sparkles.fill"
        case .environmentalOrchestra: return "pianokeys"
        case .expression: return "face.smiling.inverse"
        }
    }
}

enum ExpressionCameraSource: String, CaseIterable, Identifiable, Sendable {
    case frontTrueDepth = "TrueDepth Face"
    case rearPerson = "Point at Person"

    var id: String { rawValue }
}

enum BodyStance: String, Equatable, Sendable {
    case calm = "Grounded"
    case wideWings = "Wide Horizon"
    case skyward = "Skyward Lift"
    case conductor = "Rhythmic Stance"
    case asymmetric = "Dynamic Diagonal"
}

struct BodyPoseAngles: Equatable, Sendable {
    var valid: Bool = false
    var leftArmToBodyDeg: Float = 0
    var rightArmToBodyDeg: Float = 0
    var leftElbowBendDeg: Float = 180
    var rightElbowBendDeg: Float = 180
    var stance: BodyStance = .calm
    /// Positive = Left -> Right horizontal swipe velocity; Negative = Right -> Left
    var swipeVelocityX: Float = 0
}

struct BodySkeletonJoints: Equatable, Sendable {
    var neck: SIMD2<Float>?
    var root: SIMD2<Float>?
    var leftShoulder: SIMD2<Float>?
    var leftElbow: SIMD2<Float>?
    var leftWrist: SIMD2<Float>?
    var leftHip: SIMD2<Float>?
    var rightShoulder: SIMD2<Float>?
    var rightElbow: SIMD2<Float>?
    var rightWrist: SIMD2<Float>?
    var rightHip: SIMD2<Float>?
}

struct ExpressionState: Equatable, Sendable {
    var detected: Bool = false
    var source: ExpressionCameraSource = .frontTrueDepth
    var smileAmount: Float = 0
    var frownAmount: Float = 0
    var mouthOpenAmount: Float = 0
    var browRaiseAmount: Float = 0
    var headTilt: Float = 0
    var distanceMeters: Float = 0.55
    var armSpread: Float = 0
    var armHeight: Float = 0.5
    var bodyEnergy: Float = 0
    var moodLabel: String = "Listening…"
    var poseAngles = BodyPoseAngles()
    var skeleton = BodySkeletonJoints()
}

// MARK: - Sweeping-Filter Arpeggiator

enum ArpPattern: String, CaseIterable, Identifiable, Sendable {
    case up = "Up"
    case down = "Down"
    case upDown = "Up/Down"
    case shimmer = "Shimmer"
    case sparkle = "Sparkle"

    var id: String { rawValue }
}

struct ArpeggiatorConfig: Equatable, Sendable {
    var enabled: Bool = false
    var pattern: ArpPattern = .shimmer
    var bpm: Float = 112.0
    var engine: SynthEngineType = .analogSynth
    var volume: Float = 0.64
    var filterSweepRateHz: Float = 0.28
    var filterSweepDepth: Float = 0.85
    var filterResonance: Float = 0.58
}

enum ArpeggiatorEngine {
    static func evaluate(
        at timestamp: TimeInterval,
        config: ArpeggiatorConfig,
        chord: ChordVoicing,
        motionMod: Float,
        elbowSharpness: Float
    ) -> (frequencyHz: Float, cutoffHz: Float, stepIndex: UInt32, gateGain: Float) {
        let baseBpm = max(55.0, min(190.0, config.bpm * (1.0 + max(0, min(1, elbowSharpness)) * 0.22)))
        let stepsPerSec = Double(baseBpm / 60.0) * 4.0 // 16th-note pulse
        let exactStep = max(0.0, timestamp * stepsPerSec)
        let stepInt = Int(floor(exactStep))
        let stepFrac = Float(exactStep - floor(exactStep))

        // Build 2-octave chord note ladder
        var notes: [Float] = []
        let count = max(1, chord.chordIntervals.count)
        for oct in 4...5 {
            for deg in 0..<min(4, count) {
                notes.append(HarmonicProgressionEngine.chordFrequency(chord: chord, degreeIndex: deg, octave: oct))
            }
        }
        if notes.isEmpty { notes = [261.63] }

        let noteIdx: Int
        let len = notes.count
        switch config.pattern {
        case .up:
            noteIdx = stepInt % len
        case .down:
            noteIdx = (len - 1) - (stepInt % len)
        case .upDown:
            let cycle = max(1, len * 2 - 2)
            let pos = stepInt % cycle
            noteIdx = pos < len ? pos : (cycle - pos)
        case .shimmer:
            let pat = [0, 2, 1, 4, 2, 5, 3, 6]
            noteIdx = pat[stepInt % pat.count] % len
        case .sparkle:
            let pat = [0, 4, 2, 7, 1, 5, 3, 6]
            noteIdx = pat[stepInt % pat.count] % len
        }

        // Smooth sweeping resonant low-pass filter LFO
        let lfo = 0.5 + 0.5 * Float(sin(2.0 * Double.pi * Double(max(0.04, config.filterSweepRateHz)) * timestamp))
        let sweepFactor = max(0, min(1, lfo * config.filterSweepDepth + max(0, min(1, motionMod)) * 0.35))
        let cutoffHz = 260.0 + powf(sweepFactor, 1.55) * 6600.0

        // Crisp 16th-note pluck decay
        let gateGain = config.volume * max(0.22, expf(-stepFrac * 2.1))

        return (
            frequencyHz: notes[noteIdx],
            cutoffHz: cutoffHz,
            stepIndex: UInt32(truncatingIfNeeded: stepInt &+ 1),
            gateGain: gateGain
        )
    }
}

enum SonificationStyle: String, CaseIterable, Identifiable, Sendable {
    case rawReality = "Raw Reality"
    case musical = "Musical"

    var id: String { rawValue }

    var tagline: String {
        switch self {
        case .rawReality: return "Hear the scene — raw mathematical mapping, zero artistic filter"
        case .musical: return "Turn motion into music — evolving chords, layers & space"
        }
    }
}

// MARK: - Musical Scales, Evolving Chords & Pitch Mapping

enum MusicalScale: String, CaseIterable, Identifiable, Sendable {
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

enum HarmonyMood: String, Equatable, Sendable {
    case neutral
    case brightMajor
    case deepMinor
}

struct ChordVoicing: Equatable, Sendable {
    let name: String
    let rootSemitone: Int
    let chordIntervals: [Int]
    let scale: MusicalScale
    let mood: HarmonyMood
}

/// Generates evolving, non-repetitive cinematic chord progressions across keys & moods.
enum HarmonicProgressionEngine {
    private static let neutralSteps: [(offset: Int, suffix: String, intervals: [Int], scale: MusicalScale)] = [
        (0, "maj9", [0, 4, 7, 11, 14], .lydian),
        (9, "m9", [0, 3, 7, 10, 14], .minor),
        (5, "maj7", [0, 4, 7, 11, 16], .major),
        (2, "m9", [0, 3, 7, 10, 14], .dorian),
        (7, "sus4", [0, 5, 7, 10, 14], .pentatonic),
        (4, "m7", [0, 3, 7, 10, 12], .minor)
    ]

    private static let brightSteps: [(offset: Int, suffix: String, intervals: [Int], scale: MusicalScale)] = [
        (0, "maj9", [0, 4, 7, 11, 14], .major),
        (7, "6/9", [0, 4, 7, 9, 14], .pentatonic),
        (5, "maj7#11", [0, 4, 7, 11, 18], .lydian),
        (4, "m7", [0, 3, 7, 10, 14], .major)
    ]

    private static let minorSteps: [(offset: Int, suffix: String, intervals: [Int], scale: MusicalScale)] = [
        (9, "m9", [0, 3, 7, 10, 14], .minor),
        (5, "maj7", [0, 4, 7, 11, 14], .minor),
        (2, "m11", [0, 3, 7, 10, 17], .dorian),
        (4, "m7", [0, 3, 7, 10, 12], .minor)
    ]

    static func currentChord(
        at timestamp: TimeInterval,
        autoEvolve: Bool,
        mood: HarmonyMood,
        baseRoot: Int,
        lockedScale: MusicalScale
    ) -> ChordVoicing {
        let bank: [(offset: Int, suffix: String, intervals: [Int], scale: MusicalScale)]
        switch mood {
        case .brightMajor: bank = brightSteps
        case .deepMinor: bank = minorSteps
        case .neutral: bank = neutralSteps
        }

        let stepSeconds: TimeInterval = 7.5
        let cycleIndex = autoEvolve ? max(0, Int(floor(timestamp / stepSeconds))) : 0
        // Subtle key drift after every full cycle in neutral mode so it never traps in 1 key forever
        let keyDrift = (autoEvolve && mood == .neutral) ? ((cycleIndex / bank.count) * 5) % 12 : 0
        let step = bank[cycleIndex % bank.count]
        let absRoot = ((baseRoot + step.offset + keyDrift) % 12 + 12) % 12
        let rootName = MusicalPitchMapper.rootNoteNames[absRoot]
        let chosenScale = autoEvolve ? step.scale : lockedScale

        return ChordVoicing(
            name: "\(rootName)\(step.suffix)",
            rootSemitone: absRoot,
            chordIntervals: step.intervals,
            scale: chosenScale,
            mood: mood
        )
    }

    /// Returns a clean harmonic chord tone frequency (degreeIndex 0=root, 1=3rd, 2=5th, 3=7th, 4=9th).
    static func chordFrequency(chord: ChordVoicing, degreeIndex: Int, octave: Int) -> Float {
        let count = max(1, chord.chordIntervals.count)
        let interval = chord.chordIntervals[((degreeIndex % count) + count) % count]
        let midi = Float((octave + 1) * 12 + chord.rootSemitone + interval)
        return MusicalPitchMapper.midiToFrequency(midi)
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
        if q <= 0.001 || (scale == .chromatic && q < 0.5) {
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

enum SynthEngineType: String, CaseIterable, Identifiable, Sendable {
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

enum AudioEffectID: String, CaseIterable, Identifiable, Sendable {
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

struct AudioEffectSlot: Equatable, Sendable {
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
struct AudioEffectsRack: Equatable, Sendable {
    var reverb = AudioEffectSlot(enabled: true, amount: 0.52, motionMod: 0.45)
    var delay = AudioEffectSlot(enabled: true, amount: 0.36, motionMod: 0.40)
    var chorus = AudioEffectSlot(enabled: true, amount: 0.34, motionMod: 0.35)
    var flanger = AudioEffectSlot(enabled: false, amount: 0.25, motionMod: 0.50)
    var phaser = AudioEffectSlot(enabled: false, amount: 0.32, motionMod: 0.55)
    var distortion = AudioEffectSlot(enabled: false, amount: 0.22, motionMod: 0.60)
    var bitcrush = AudioEffectSlot(enabled: false, amount: 0.20, motionMod: 0.50)
    var tapeSaturation = AudioEffectSlot(enabled: true, amount: 0.30, motionMod: 0.35)
    var autoPan = AudioEffectSlot(enabled: true, amount: 0.28, motionMod: 0.65)
    var spatialAudio = AudioEffectSlot(enabled: true, amount: 0.85, motionMod: 0.50)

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

enum SpatialZone: String, CaseIterable, Identifiable, Sendable {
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

struct SoundscapeLayerConfig: Identifiable, Equatable, Sendable {
    let id: Int
    var name: String
    var zone: SpatialZone
    var engine: SynthEngineType
    var enabled: Bool
    var volume: Float
    var octaveOffset: Int

    static let defaultLayers: [SoundscapeLayerConfig] = [
        SoundscapeLayerConfig(id: 0, name: "Deep Evolving Pads", zone: .left, engine: .ambientPad, enabled: true, volume: 0.75, octaveOffset: -1),
        SoundscapeLayerConfig(id: 1, name: "Sparkling Textures", zone: .right, engine: .granularSynth, enabled: true, volume: 0.68, octaveOffset: 1),
        SoundscapeLayerConfig(id: 2, name: "Physical Strings", zone: .center, engine: .physicalModeling, enabled: true, volume: 0.78, octaveOffset: 0),
        SoundscapeLayerConfig(id: 3, name: "Bass Drones", zone: .near, engine: .drone, enabled: true, volume: 0.70, octaveOffset: -2),
        SoundscapeLayerConfig(id: 4, name: "Percussive Particles", zone: .far, engine: .bell, enabled: true, volume: 0.65, octaveOffset: 1)
    ]
}

enum OrchestraRole: String, CaseIterable, Identifiable, Sendable {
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

    var chordDegreeIndex: Int {
        switch self {
        case .floor: return 0
        case .chair: return 2
        case .wall: return 1
        case .object: return 3
        case .person: return 4
        case .desk: return 2
        }
    }

    var chordOctave: Int {
        switch self {
        case .floor: return 2
        case .chair: return 2
        case .wall: return 3
        case .object: return 4
        case .person: return 4
        case .desk: return 5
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

struct OrchestraVoiceTelemetry: Identifiable, Equatable, Sendable {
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

struct HandChannelConfig: Identifiable, Equatable, Sendable {
    let id: Int
    var name: String
    var engine: SynthEngineType
    var enabled: Bool
    var volume: Float
    var octaveOffset: Int
    var chordDegree: Int

    static let defaultChannels: [HandChannelConfig] = [
        HandChannelConfig(id: 0, name: "Ch 1 · Deep Pad", engine: .ambientPad, enabled: true, volume: 0.78, octaveOffset: -1, chordDegree: 0),
        HandChannelConfig(id: 1, name: "Ch 2 · Vocal Choir", engine: .choir, enabled: true, volume: 0.76, octaveOffset: 0, chordDegree: 1),
        HandChannelConfig(id: 2, name: "Ch 3 · Melodic Lead", engine: .wavetable, enabled: true, volume: 0.82, octaveOffset: 0, chordDegree: 2),
        HandChannelConfig(id: 3, name: "Ch 4 · Sparkle Bells", engine: .granularSynth, enabled: true, volume: 0.72, octaveOffset: 1, chordDegree: 4)
    ]
}

struct TrackedHandState: Equatable, Sendable {
    var slotIndex: Int = 0
    var detected: Bool = false
    var screenPosition: SIMD2<Float> = SIMD2<Float>(0.5, 0.5)
    var distanceMeters: Float = 0.25
    var heightNormalized: Float = 0.5
    var velocity: Float = 0
    var acceleration: Float = 0
    var pinchOpenness: Float = 0.5
}

struct HandTrackingSnapshot: Equatable, Sendable {
    var primaryHand = TrackedHandState()
    var secondaryHand = TrackedHandState()
    var hands: [TrackedHandState] = []
    var handCount: Int = 0
    var usedDepthFallback: Bool = false
}

struct ZoneMotionMetrics: Equatable, Sendable {
    var energy: Float = 0
    var proximityMeters: Float = 1.8
    var velocity: Float = 0
    var verticalCenter: Float = 0.5
    var centroid: SIMD2<Float> = SIMD2<Float>(0.5, 0.5)
}

struct MotionAnalysisSnapshot: Equatable, Sendable {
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
