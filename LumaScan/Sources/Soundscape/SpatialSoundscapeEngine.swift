import ARKit
import AVFoundation
import Combine
import CoreMotion
import Foundation
import UIKit
import Vision
import simd

// MARK: - Testable Mapping Builder (All 6 Modes + Evolving Harmony + Expression)

enum SoundscapeMappingBuilder {
    struct ConfigSnapshot: Sendable {
        var mode: SoundscapeMode = .motionSonification
        var sonificationStyle: SonificationStyle = .musical
        var selectedEngine: SynthEngineType = .ambientPad
        var scale: MusicalScale = .pentatonic
        var rootSemitone: Int = 0
        var customPitchClasses: Set<Int> = [0, 2, 4, 7, 9]
        var pitchQuantizeAmount: Float = 0.85
        var thereminRangeMeters: Float = 0.34 // ~1.1 ft default close-range playability
        var autoEvolveHarmony: Bool = true
        var expressionCameraSource: ExpressionCameraSource = .frontTrueDepth
        var useFrontTrueDepthForHands: Bool = true
        var handChannels: [HandChannelConfig] = HandChannelConfig.defaultChannels
        var layers: [SoundscapeLayerConfig] = SoundscapeLayerConfig.defaultLayers
        var effects: AudioEffectsRack = .musicalDefault
        var arpeggiator = ArpeggiatorConfig()
        var swishEnabled: Bool = true
        var isMuted: Bool = false
    }

    struct MappingOutput {
        let packet: DSPControlPacket
        let activeFrequencyHz: Float
        let activeNoteLabel: String
        let chordName: String
        let conductingLabel: String
    }

    static func buildControlPacket(
        config: ConfigSnapshot,
        motion: MotionAnalysisSnapshot,
        hands: HandTrackingSnapshot,
        orchestraVoices: [OrchestraVoiceTelemetry],
        expression: ExpressionState = ExpressionState(),
        sessionElapsed: TimeInterval = 0,
        touchPrimary: TrackedHandState? = nil,
        touchSecondary: TrackedHandState? = nil,
        touchHands: [TrackedHandState] = [],
        impulseID: UInt32,
        swishID: UInt32 = 0,
        swishDirection: Float = 0,
        swishIntensity: Float = 0
    ) -> MappingOutput {
        var packet = DSPControlPacket()
        packet.effects = config.effects
        packet.isMuted = config.isMuted
        packet.motionIntensity = max(motion.motionMagnitude, expression.bodyEnergy)
        packet.motionDirectionX = motion.motionDirection.x
        packet.masterGain = 0.85
        if config.swishEnabled && swishIntensity > 0.08 {
            packet.swishID = swishID
            packet.swishDirection = swishDirection
            packet.swishIntensity = swishIntensity
        }

        // Select harmonic mood dynamically from facial/body expression or sweeping motion
        let mood: HarmonyMood
        if expression.detected && (config.mode == .expression || (config.mode == .dualHandTheremin && config.useFrontTrueDepthForHands)) {
            if expression.smileAmount > expression.frownAmount + 0.10 || expression.poseAngles.stance == .skyward {
                mood = .brightMajor
            } else if expression.frownAmount > expression.smileAmount + 0.10 {
                mood = .deepMinor
            } else {
                mood = .neutral
            }
        } else if motion.motionMagnitude > 0.52 && motion.motionSmoothness > 0.62 {
            mood = .brightMajor
        } else {
            mood = .neutral
        }

        let chord = HarmonicProgressionEngine.currentChord(
            at: sessionElapsed,
            autoEvolve: config.autoEvolveHarmony,
            mood: mood,
            baseRoot: config.rootSemitone,
            lockedScale: config.scale
        )
        let activeScale = config.autoEvolveHarmony ? chord.scale : config.scale
        let activeRoot = config.autoEvolveHarmony ? chord.rootSemitone : config.rootSemitone

        var headlineFreq: Float = 0
        var conductingLabel = ""

        switch config.mode {
        case .motionSonification:
            let isRaw = (config.sonificationStyle == .rawReality)
            packet.bypassEffectsForRawMode = isRaw

            if isRaw {
                let proxNorm = max(0, min(1, 1.0 - (motion.proximityMeters - 0.25) / 3.55))
                let rawHz = MusicalPitchMapper.exponentialFrequency(normalized: proxNorm, minHz: 73.42, octaves: 3.5)
                let speedGain = min(0.92, motion.rawMagnitude * 1.45 + motion.motionSpeed * 0.28)
                let cutoff = 300.0 + motion.motionSmoothness * 7500.0

                var v0 = VoiceControlTarget()
                v0.active = speedGain > 0.015
                v0.engine = config.selectedEngine
                v0.frequencyHz = rawHz
                v0.gain = speedGain
                v0.cutoffHz = cutoff
                v0.resonance = 0.12
                v0.timbre = max(0.08, min(0.95, motion.harmonicComplexity))
                v0.pan = max(-0.92, min(0.92, motion.motionDirection.x))
                v0.distanceMeters = motion.proximityMeters
                v0.pitchGlideRate = 0.0025
                v0.impulseID = impulseID
                v0.impulseStrength = min(1.0, motion.motionMagnitude * 1.3)
                packet[0] = v0
                headlineFreq = rawHz
            } else {
                // Musical Motion Mode: layered ambient bed + motion-driven melodic voice + shimmer
                let energy = max(motion.motionMagnitude, min(1.0, motion.motionSpeed * 0.45))

                // Layer A: Deep breathing chord foundation pad
                let padHz = HarmonicProgressionEngine.chordFrequency(chord: chord, degreeIndex: 0, octave: 3)
                var v0 = VoiceControlTarget()
                v0.active = true
                v0.engine = .ambientPad
                v0.frequencyHz = padHz
                v0.gain = min(0.46, 0.10 + energy * 0.36)
                v0.cutoffHz = 420.0 + motion.motionSmoothness * 2200.0 + energy * 1600.0
                v0.resonance = 0.24
                v0.timbre = 0.42
                v0.pan = max(-0.4, min(0.4, -motion.motionDirection.x * 0.35))
                v0.pitchGlideRate = 0.00028
                v0.releaseRate = 0.00007
                packet[0] = v0

                // Layer B: Expressive motion lead driven by HOW MUCH stuff moves + speed + height
                let motionPitchNorm = max(
                    0,
                    min(
                        1,
                        motion.motionMagnitude * 0.55
                        + min(1.0, motion.motionSpeed / 2.2) * 0.30
                        + (motion.motionDirection.y * 0.15 + 0.15)
                    )
                )
                let rawLead = MusicalPitchMapper.exponentialFrequency(normalized: motionPitchNorm, minHz: 146.83, octaves: 2.6)
                let tunedLead = MusicalPitchMapper.mapFrequency(
                    rawLead,
                    scale: activeScale,
                    rootSemitone: activeRoot,
                    customPitchClasses: config.customPitchClasses,
                    quantizeAmount: max(0.8, config.pitchQuantizeAmount)
                )
                let leadGain = min(0.75, energy * 0.85)
                var v1 = VoiceControlTarget()
                v1.active = leadGain > 0.02
                v1.engine = config.selectedEngine
                v1.frequencyHz = tunedLead
                v1.gain = leadGain
                v1.cutoffHz = 520.0 + motion.motionSmoothness * 4600.0 + energy * 2200.0
                v1.resonance = 0.28
                v1.timbre = max(0.15, min(0.95, motion.harmonicComplexity))
                v1.vibratoDepth = min(0.85, motion.motionSpeed * 0.22)
                v1.pan = max(-0.88, min(0.88, motion.motionDirection.x))
                v1.distanceMeters = motion.proximityMeters
                v1.pitchGlideRate = 0.00045
                v1.releaseRate = 0.00008
                v1.impulseID = impulseID
                v1.impulseStrength = min(1.0, energy * 1.2)
                packet[1] = v1
                headlineFreq = leadGain > 0.06 ? tunedLead : padHz

                // Layer C: Sparkling upper-9th granular bloom during active sweeps
                let sparkleGain = max(0, min(0.42, (energy - 0.12) * 0.55))
                if sparkleGain > 0.02 {
                    var v2 = VoiceControlTarget()
                    v2.active = true
                    v2.engine = .granularSynth
                    v2.frequencyHz = HarmonicProgressionEngine.chordFrequency(chord: chord, degreeIndex: 4, octave: 5)
                    v2.gain = sparkleGain
                    v2.cutoffHz = 3600
                    v2.timbre = min(0.95, 0.35 + energy * 0.5)
                    v2.pan = -v1.pan * 0.5
                    v2.pitchGlideRate = 0.00035
                    v2.releaseRate = 0.00006
                    packet[2] = v2
                }

                // Layer D: Periodic FFT harmonic chime
                if motion.periodicityConfidence > 0.35 && motion.dominantMotionHz > 0.2 && energy > 0.05 {
                    let fftNote = MusicalPitchMapper.frequencyFromPeriodicRate(
                        motion.dominantMotionHz,
                        scale: activeScale,
                        rootSemitone: activeRoot,
                        customPitchClasses: config.customPitchClasses,
                        musical: true
                    )
                    var v3 = VoiceControlTarget()
                    v3.active = true
                    v3.engine = .bell
                    v3.frequencyHz = fftNote
                    v3.gain = min(0.42, energy * motion.periodicityConfidence * 0.60)
                    v3.cutoffHz = 4400
                    v3.timbre = 0.58
                    v3.pan = -v1.pan * 0.65
                    v3.impulseID = impulseID
                    v3.impulseStrength = motion.periodicityConfidence
                    packet[3] = v3
                }
            }

        case .multiLayer:
            packet.bypassEffectsForRawMode = false
            for (slotIdx, layer) in config.layers.prefix(DSPControlPacket.maxVoices).enumerated() {
                guard layer.enabled else { continue }
                let metrics = motion.zones[layer.zone] ?? ZoneMotionMetrics()
                let degreeIdx = layer.id % 5
                let baseOctave = max(2, min(6, 4 + layer.octaveOffset))
                let chordBase = HarmonicProgressionEngine.chordFrequency(chord: chord, degreeIndex: degreeIdx, octave: baseOctave)

                // Subtle height/proximity melodic inflection inside each spatial zone, snapped to evolving chord scale
                let melodicLift = powf(2.0, (metrics.verticalCenter - 0.5) * 0.6)
                let tunedHz = MusicalPitchMapper.mapFrequency(
                    chordBase * melodicLift,
                    scale: activeScale,
                    rootSemitone: activeRoot,
                    customPitchClasses: config.customPitchClasses,
                    quantizeAmount: 1.0
                )

                let baseIdle: Float = (layer.engine == .ambientPad || layer.engine == .drone) ? 0.06 : 0.0
                let layerGain = min(0.75, (baseIdle + metrics.energy * 0.85) * layer.volume)
                var v = VoiceControlTarget()
                v.active = layerGain > 0.015
                v.engine = layer.engine
                v.frequencyHz = tunedHz
                v.gain = layerGain
                v.cutoffHz = 420.0 + metrics.velocity * 2600.0 + motion.motionSmoothness * 1600.0
                v.resonance = 0.24
                v.timbre = max(0.18, min(0.95, 0.30 + metrics.energy * 0.62))
                v.pan = layer.zone.defaultPan
                v.distanceMeters = metrics.proximityMeters
                v.pitchGlideRate = 0.00035
                v.releaseRate = 0.00007
                v.impulseID = impulseID
                v.impulseStrength = metrics.energy
                packet[slotIdx] = v

                if headlineFreq == 0 || metrics.energy > 0.18 {
                    headlineFreq = tunedHz
                }
            }

        case .theremin:
            packet.bypassEffectsForRawMode = false
            let activeHand = (touchPrimary?.detected == true) ? touchPrimary! : hands.primaryHand
            let minD: Float = 0.06
            let maxD = max(0.20, config.thereminRangeMeters)

            if activeHand.detected {
                let distNorm = max(0, min(1, (maxD - max(minD, activeHand.distanceMeters)) / (maxD - minD)))
                let rawHz = MusicalPitchMapper.exponentialFrequency(normalized: distNorm, minHz: 130.81, octaves: 3.0)
                let tunedHz = MusicalPitchMapper.mapFrequency(
                    rawHz,
                    scale: activeScale,
                    rootSemitone: activeRoot,
                    customPitchClasses: config.customPitchClasses,
                    quantizeAmount: config.pitchQuantizeAmount
                )

                let vol = max(0.08, min(0.92, activeHand.heightNormalized * 0.92))
                let vib = min(1.35, activeHand.velocity * 0.42)
                let fxDrive = min(1.0, activeHand.acceleration * 0.12)
                packet.motionIntensity = max(packet.motionIntensity, fxDrive)

                var v0 = VoiceControlTarget()
                v0.active = true
                v0.engine = config.selectedEngine
                v0.frequencyHz = tunedHz
                v0.gain = vol
                v0.cutoffHz = 700.0 + activeHand.heightNormalized * 4600.0 + activeHand.pinchOpenness * 1800.0
                v0.resonance = 0.22
                v0.timbre = max(0.15, min(0.95, activeHand.pinchOpenness))
                v0.vibratoDepth = vib
                v0.vibratoRateHz = 5.2
                v0.pan = (activeHand.screenPosition.x - 0.5) * 1.4
                v0.distanceMeters = activeHand.distanceMeters
                v0.pitchGlideRate = 0.00075
                v0.releaseRate = 0.00010
                v0.impulseID = impulseID
                v0.impulseStrength = vol
                packet[0] = v0

                // Soft warm evolving chord bed underneath the Theremin melody
                var v1 = VoiceControlTarget()
                v1.active = true
                v1.engine = .ambientPad
                v1.frequencyHz = HarmonicProgressionEngine.chordFrequency(chord: chord, degreeIndex: 0, octave: 3)
                v1.gain = min(0.32, vol * 0.36)
                v1.cutoffHz = 1600
                v1.timbre = 0.38
                v1.pitchGlideRate = 0.00025
                v1.releaseRate = 0.00006
                packet[1] = v1

                headlineFreq = tunedHz
            }

        case .dualHandTheremin:
            packet.bypassEffectsForRawMode = false
            let minD: Float = 0.06
            let maxD = max(0.20, config.thereminRangeMeters)

            let resolvedHands: [TrackedHandState]
            if !touchHands.isEmpty {
                resolvedHands = Array(touchHands.filter(\.detected).prefix(4))
            } else if touchPrimary?.detected == true {
                resolvedHands = [touchPrimary, touchSecondary].compactMap { $0 }.filter(\.detected)
            } else if !hands.hands.isEmpty {
                resolvedHands = Array(hands.hands.filter(\.detected).prefix(4))
            } else {
                resolvedHands = [hands.primaryHand, hands.secondaryHand].filter(\.detected)
            }

            let mouthFilterBoost: Float = expression.detected ? expression.mouthOpenAmount * 2400.0 : 0.0

            if resolvedHands.count >= 3 {
                // 3- or 4-Hand Auto-Detected Sweeping Multi-Channel Soundscape!
                var usedChannels = Set<Int>()
                var maxAccel: Float = 0
                var topGain: Float = -1

                for (idx, hand) in resolvedHands.enumerated() {
                    var chIdx = (hand.slotIndex >= 0 && hand.slotIndex < 4) ? hand.slotIndex : idx
                    if usedChannels.contains(chIdx) {
                        chIdx = (0..<4).first(where: { !usedChannels.contains($0) }) ?? (idx % 4)
                    }
                    usedChannels.insert(chIdx)

                    let ch = config.handChannels[min(config.handChannels.count - 1, chIdx)]
                    guard ch.enabled else { continue }

                    let distNorm = max(0, min(1, (maxD - max(minD, hand.distanceMeters)) / (maxD - minD)))
                    let octaveMul = powf(2.0, Float(ch.octaveOffset))
                    let rawHz = MusicalPitchMapper.exponentialFrequency(normalized: distNorm, minHz: 130.81, octaves: 2.8) * octaveMul
                    let tunedHz = MusicalPitchMapper.mapFrequency(
                        rawHz,
                        scale: activeScale,
                        rootSemitone: activeRoot,
                        customPitchClasses: config.customPitchClasses,
                        quantizeAmount: max(0.75, config.pitchQuantizeAmount)
                    )

                    let vol = max(0.10, min(0.88, (0.14 + hand.heightNormalized * 0.78) * ch.volume))
                    var v = VoiceControlTarget()
                    v.active = true
                    v.engine = ch.engine
                    v.frequencyHz = tunedHz
                    v.gain = vol
                    v.cutoffHz = 480.0 + hand.heightNormalized * 5200.0 + mouthFilterBoost
                    v.resonance = 0.25
                    v.timbre = max(0.15, min(0.95, hand.pinchOpenness))
                    v.vibratoDepth = min(1.3, hand.velocity * 0.42)
                    v.vibratoRateHz = 5.2
                    v.pan = max(-0.95, min(0.95, (hand.screenPosition.x - 0.5) * 1.9))
                    v.distanceMeters = hand.distanceMeters
                    v.pitchGlideRate = 0.00060
                    v.releaseRate = 0.00008
                    v.impulseID = impulseID
                    v.impulseStrength = vol
                    packet[chIdx] = v

                    maxAccel = max(maxAccel, hand.acceleration)
                    if vol > topGain {
                        topGain = vol
                        headlineFreq = tunedHz
                    }
                }

                // Unifying evolving root chord pad underneath all 4 hand channels
                var v4 = VoiceControlTarget()
                v4.active = true
                v4.engine = .ambientPad
                v4.frequencyHz = HarmonicProgressionEngine.chordFrequency(chord: chord, degreeIndex: 0, octave: 3)
                v4.gain = 0.22
                v4.cutoffHz = 1300 + mouthFilterBoost * 0.6
                v4.pitchGlideRate = 0.00025
                packet[4] = v4

                packet.motionIntensity = max(packet.motionIntensity, min(1.0, maxAccel * 0.09))
            } else if !resolvedHands.isEmpty {
                // 1 or 2 hands: Sort left->right so right-most hand is always Pitch (Hand A) and left-most is Volume/Timbre (Hand B)
                let xSorted = resolvedHands.sorted { $0.screenPosition.x < $1.screenPosition.x }
                let handA = xSorted[xSorted.count - 1]
                let handB = xSorted.count > 1 ? xSorted[0] : nil
                let distNorm = max(0, min(1, (maxD - max(minD, handA.distanceMeters)) / (maxD - minD)))
                let rawHz = MusicalPitchMapper.exponentialFrequency(normalized: distNorm, minHz: 130.81, octaves: 3.1)
                let tunedHz = MusicalPitchMapper.mapFrequency(
                    rawHz,
                    scale: activeScale,
                    rootSemitone: activeRoot,
                    customPitchClasses: config.customPitchClasses,
                    quantizeAmount: config.pitchQuantizeAmount
                )

                let vol = handB.map { max(0.06, min(0.95, $0.heightNormalized * 0.95)) }
                    ?? max(0.08, min(0.88, handA.heightNormalized * 0.88))

                let timbreB = handB.map { max(0.10, min(0.98, (maxD - max(minD, $0.distanceMeters)) / (maxD - minD))) }
                    ?? handA.pinchOpenness

                let fxDrive = handB.map { min(1.0, (handA.acceleration + $0.acceleration) * 0.08) }
                    ?? min(1.0, handA.acceleration * 0.12)
                packet.motionIntensity = max(packet.motionIntensity, fxDrive)

                var v0 = VoiceControlTarget()
                v0.active = true
                v0.engine = config.selectedEngine
                v0.frequencyHz = tunedHz
                v0.gain = vol
                v0.cutoffHz = 550.0 + timbreB * 6400.0 + mouthFilterBoost
                v0.resonance = 0.25
                v0.timbre = timbreB
                v0.vibratoDepth = min(1.35, handA.velocity * 0.45)
                v0.vibratoRateHz = 5.4
                v0.pan = (handA.screenPosition.x - 0.5) * 1.2
                v0.distanceMeters = handA.distanceMeters
                v0.pitchGlideRate = 0.00075
                v0.releaseRate = 0.00009
                v0.impulseID = impulseID
                v0.impulseStrength = vol
                packet[0] = v0

                if let handB {
                    var v1 = VoiceControlTarget()
                    v1.active = true
                    v1.engine = .choir
                    v1.frequencyHz = HarmonicProgressionEngine.chordFrequency(chord: chord, degreeIndex: 1, octave: 4)
                    v1.gain = min(0.45, vol * (0.18 + timbreB * 0.45))
                    v1.cutoffHz = 1400 + timbreB * 3200 + mouthFilterBoost
                    v1.timbre = handB.pinchOpenness
                    v1.pan = (handB.screenPosition.x - 0.5) * 1.2
                    v1.distanceMeters = handB.distanceMeters
                    v1.pitchGlideRate = 0.00035
                    packet[1] = v1
                }

                var v2 = VoiceControlTarget()
                v2.active = true
                v2.engine = .drone
                v2.frequencyHz = HarmonicProgressionEngine.chordFrequency(chord: chord, degreeIndex: 0, octave: 3)
                v2.gain = min(0.28, vol * 0.30)
                v2.cutoffHz = 1100 + mouthFilterBoost * 0.5
                v2.pitchGlideRate = 0.00025
                packet[2] = v2

                headlineFreq = tunedHz
            }

        case .environmentalOrchestra:
            packet.bypassEffectsForRawMode = false
            // Deduplicated, spotlight-conducted voices strictly locked to the evolving chord progression
            for (idx, voice) in orchestraVoices.prefix(DSPControlPacket.maxVoices).enumerated() {
                let isSpotlight = (idx == 0)
                let roleGain = isSpotlight
                    ? min(0.72, 0.18 + voice.energy * 0.65)
                    : min(0.26, max(0, voice.energy - 0.14) * 0.35)

                guard roleGain > 0.015 else { continue }

                let tunedHz = HarmonicProgressionEngine.chordFrequency(
                    chord: chord,
                    degreeIndex: voice.role.chordDegreeIndex,
                    octave: voice.role.chordOctave
                )

                var v = VoiceControlTarget()
                v.active = true
                v.engine = voice.role.defaultEngine
                v.frequencyHz = tunedHz
                v.gain = roleGain
                v.cutoffHz = isSpotlight ? (900.0 + voice.energy * 4200.0) : 1400.0
                v.resonance = 0.22
                v.timbre = max(0.22, min(0.90, voice.energy * 0.85))
                v.pan = max(-0.92, min(0.92, voice.azimuth))
                v.azimuth = voice.azimuth
                v.distanceMeters = voice.distanceMeters
                v.pitchGlideRate = 0.0003
                v.releaseRate = 0.00006
                v.impulseID = impulseID
                v.impulseStrength = voice.energy
                packet[idx] = v

                if isSpotlight {
                    headlineFreq = tunedHz
                    conductingLabel = voice.label
                }
            }

        case .expression:
            packet.bypassEffectsForRawMode = false

            // Combine TrueDepth / Rear body expression with optional touch-play fallback
            var activeExpr = expression
            if let tp = touchPrimary, tp.detected {
                activeExpr.detected = true
                activeExpr.smileAmount = tp.screenPosition.x > 0.55 ? (tp.screenPosition.x - 0.55) * 2.1 : 0
                activeExpr.frownAmount = tp.screenPosition.x < 0.45 ? (0.45 - tp.screenPosition.x) * 2.1 : 0
                activeExpr.mouthOpenAmount = tp.heightNormalized
                activeExpr.browRaiseAmount = tp.heightNormalized * 0.8
                activeExpr.headTilt = (tp.screenPosition.x - 0.5) * 1.4
                activeExpr.armSpread = 0.5
            }

            let mouth = activeExpr.mouthOpenAmount
            let brow = activeExpr.browRaiseAmount
            let smile = activeExpr.smileAmount
            let frown = activeExpr.frownAmount
            let presence: Float = activeExpr.detected ? 1.0 : 0.35

            // Body Pose Angles -> expressive musical lift, stereo spread & resonance
            let angles = activeExpr.poseAngles
            let avgArmDeg = angles.valid ? 0.5 * (angles.leftArmToBodyDeg + angles.rightArmToBodyDeg) : 0
            let armLiftNorm = min(1.0, avgArmDeg / 150.0)
            let minElbowDeg = angles.valid ? min(angles.leftElbowBendDeg, angles.rightElbowBendDeg) : 180.0
            let elbowSharpness = angles.valid ? max(0, min(1, (165.0 - minElbowDeg) / 110.0)) : 0
            let stanceAsymPan: Float = angles.valid
                ? max(-0.85, min(0.85, (angles.rightArmToBodyDeg - angles.leftArmToBodyDeg) / 95.0))
                : activeExpr.headTilt * 0.45

            // Voice 0: Warm evolving chord foundation pad (widens with Wide Horizon / Wing stances)
            let padFreq = HarmonicProgressionEngine.chordFrequency(chord: chord, degreeIndex: 0, octave: 3)
            var v0 = VoiceControlTarget()
            v0.active = true
            v0.engine = .ambientPad
            v0.frequencyHz = padFreq
            v0.gain = min(0.60, (0.20 + mouth * 0.32 + smile * 0.14 + armLiftNorm * 0.16) * presence)
            v0.cutoffHz = 450.0 + mouth * 4800.0 + activeExpr.armSpread * 1800.0 + armLiftNorm * 1400.0
            v0.resonance = 0.25 + elbowSharpness * 0.32
            v0.timbre = max(0.20, min(0.95, 0.32 + mouth * 0.45 + smile * 0.22 + armLiftNorm * 0.18))
            v0.pan = stanceAsymPan * 0.4
            v0.pitchGlideRate = 0.0003
            v0.releaseRate = 0.00006
            packet[0] = v0

            // Voice 1: Expressive Vocal Choir / Stance Melody (arm angle lifts chord voicing)
            let choirDeg: Int
            switch angles.stance {
            case .skyward: choirDeg = 4
            case .wideWings: choirDeg = 2
            case .conductor: choirDeg = 3
            case .asymmetric: choirDeg = angles.leftArmToBodyDeg > angles.rightArmToBodyDeg ? 1 : 3
            case .calm: choirDeg = smile > frown ? 1 : (frown > 0.2 ? 3 : 2)
            }
            let choirOct = (angles.valid && avgArmDeg > 110) ? 5 : 4
            let choirFreq = HarmonicProgressionEngine.chordFrequency(chord: chord, degreeIndex: choirDeg, octave: choirOct)
            var v1 = VoiceControlTarget()
            v1.active = activeExpr.detected
            v1.engine = (config.selectedEngine == .ambientPad || config.selectedEngine == .drone) ? .choir : config.selectedEngine
            v1.frequencyHz = choirFreq
            v1.gain = min(0.75, (0.14 + mouth * 0.56 + armLiftNorm * 0.22) * presence)
            v1.cutoffHz = 520.0 + mouth * 5800.0 + armLiftNorm * 1600.0
            v1.resonance = 0.22 + elbowSharpness * 0.35
            v1.timbre = max(0.08, min(0.95, mouth * 0.78 + smile * 0.18 + elbowSharpness * 0.22))
            v1.vibratoDepth = min(0.95, activeExpr.bodyEnergy * 0.45 + smile * 0.25 + elbowSharpness * 0.25)
            v1.pan = stanceAsymPan
            v1.pitchGlideRate = 0.0004
            v1.releaseRate = 0.00008
            packet[1] = v1

            // Voice 2: Upper-octave shimmer bells lifted by raised eyebrows, Skyward stance, or arm lift
            let shimmerEnergy = max(brow, max(armLiftNorm > 0.6 ? (armLiftNorm - 0.6) * 2.2 : 0, activeExpr.armHeight > 0.55 ? (activeExpr.armHeight - 0.55) * 2.0 : 0))
            if shimmerEnergy > 0.15 {
                var v2 = VoiceControlTarget()
                v2.active = true
                v2.engine = .bell
                v2.frequencyHz = HarmonicProgressionEngine.chordFrequency(chord: chord, degreeIndex: 4, octave: 5)
                v2.gain = min(0.42, shimmerEnergy * 0.45)
                v2.cutoffHz = 5200
                v2.timbre = 0.65
                v2.pan = -stanceAsymPan * 0.6
                v2.impulseID = impulseID
                v2.impulseStrength = shimmerEnergy
                packet[2] = v2
            }

            // Voice 3: Deep minor/sadness cello drone foundation when frowning
            if frown > 0.12 {
                var v3 = VoiceControlTarget()
                v3.active = true
                v3.engine = .drone
                v3.frequencyHz = HarmonicProgressionEngine.chordFrequency(chord: chord, degreeIndex: 0, octave: 2)
                v3.gain = min(0.48, 0.16 + frown * 0.35)
                v3.cutoffHz = 480 + mouth * 1200
                v3.timbre = min(0.7, frown * 0.8)
                v3.pitchGlideRate = 0.00025
                packet[3] = v3
            }

            // Optional hands in front of TrueDepth layer extra expressive melodies on slots 4...6
            for (hIdx, hand) in hands.hands.prefix(3).enumerated() where hand.detected {
                var hv = VoiceControlTarget()
                hv.active = true
                hv.engine = (hIdx % 2 == 0) ? .granularSynth : .physicalModeling
                hv.frequencyHz = HarmonicProgressionEngine.chordFrequency(chord: chord, degreeIndex: (hIdx + 2) % 5, octave: 4 + (hIdx % 2))
                hv.gain = min(0.42, 0.14 + hand.heightNormalized * 0.35)
                hv.cutoffHz = 1200 + hand.heightNormalized * 4200
                hv.timbre = hand.pinchOpenness
                hv.pan = (hand.screenPosition.x - 0.5) * 1.6
                hv.pitchGlideRate = 0.0005
                packet[4 + hIdx] = hv
            }

            headlineFreq = activeExpr.detected ? choirFreq : padFreq
        }

        // Voice 7: Resonant Frequency-Sweep Arpeggiator (active in any musical mode when enabled)
        let isRawMotionOnly = (config.mode == .motionSonification && config.sonificationStyle == .rawReality)
        if config.arpeggiator.enabled && !isRawMotionOnly {
            let elbowSharp: Float = expression.poseAngles.valid
                ? max(0, min(1, (165.0 - min(expression.poseAngles.leftElbowBendDeg, expression.poseAngles.rightElbowBendDeg)) / 110.0))
                : 0
            let modAmount = max(motion.motionMagnitude, max(expression.mouthOpenAmount, expression.bodyEnergy))
            let arpStep = ArpeggiatorEngine.evaluate(
                at: sessionElapsed,
                config: config.arpeggiator,
                chord: chord,
                motionMod: modAmount,
                elbowSharpness: elbowSharp
            )

            var arpVoice = VoiceControlTarget()
            arpVoice.active = true
            arpVoice.engine = config.arpeggiator.engine
            arpVoice.frequencyHz = arpStep.frequencyHz
            arpVoice.gain = arpStep.gateGain
            arpVoice.cutoffHz = arpStep.cutoffHz
            arpVoice.resonance = config.arpeggiator.filterResonance
            arpVoice.timbre = max(0.25, min(0.92, 0.45 + modAmount * 0.45))
            arpVoice.pan = sinf(Float(sessionElapsed) * 0.9) * 0.42
            arpVoice.pitchGlideRate = 0.008 // crisp stepped arp transitions
            arpVoice.releaseRate = 0.00022
            arpVoice.impulseID = arpStep.stepIndex
            arpVoice.impulseStrength = 0.85
            packet[7] = arpVoice

            if headlineFreq < 16 {
                headlineFreq = arpStep.frequencyHz
            }
        }
        packet.swishBaseFreqHz = max(180.0, HarmonicProgressionEngine.chordFrequency(chord: chord, degreeIndex: 2, octave: 4))

        let note = headlineFreq > 16 ? MusicalPitchMapper.noteName(for: headlineFreq) : "—"
        return MappingOutput(
            packet: packet,
            activeFrequencyHz: headlineFreq,
            activeNoteLabel: note,
            chordName: chord.name,
            conductingLabel: conductingLabel
        )
    }
}

// MARK: - Non-Isolated Pipeline Bridge (Thread-Safe Real-Time ARKit -> DSP)

private final class SoundscapePipelineBridge: @unchecked Sendable {
    let lock = NSLock()
    let dsp: MultiVoiceSoundscapeDSP
    let motionAnalyzer = LiDARMotionAnalyzer()
    let handTracker = HandThereminTracker()
    let expressionTracker = ExpressionTracker()
    let personQueue = DispatchQueue(label: "com.timspinops.lumascan.personcheck", qos: .utility)

    var configSnapshot = SoundscapeMappingBuilder.ConfigSnapshot()
    var sharedTinyBoost: Float = 1.8
    var sessionStartTime: TimeInterval = Date().timeIntervalSinceReferenceDate
    var lastCameraPosition: SIMD3<Float>?
    var lastCameraTransform: simd_float4x4 = matrix_identity_float4x4
    var latestMotion = MotionAnalysisSnapshot()
    var latestOrchestra: [OrchestraVoiceTelemetry] = []
    var latestAnchors: [UUID: LiDARMotionAnalyzer.RawOrchestraAnchor] = [:]
    var latestHeadlineFreq: Float = 0
    var latestHeadlineNote: String = "—"
    var latestChordName: String = "Cmaj9"
    var latestConductingLabel: String = ""
    var impulseCounter: UInt32 = 1
    var lastImpulseAt: TimeInterval = 0
    var swishCounter: UInt32 = 0
    var lastSwishAt: TimeInterval = 0
    var lastSwishWallTime: TimeInterval = 0
    var lastSwishDir: Float = 0
    var lastSwishIntensity: Float = 0
    var previousHandX: Float?
    var previousHandTime: TimeInterval = 0
    var lastOrchestraUpdate: TimeInterval = 0
    var lastPersonCheckAt: TimeInterval = 0
    var detectedPersonAnchor: LiDARMotionAnalyzer.RawOrchestraAnchor?
    var isCheckingPerson = false
    var touchPrimary: TrackedHandState?
    var touchSecondary: TrackedHandState?
    var touchHands: [TrackedHandState] = []
    var isTrueDepthSupportedFlag = false

    init(sampleRate: Double = 44100.0) {
        self.dsp = MultiVoiceSoundscapeDSP(sampleRate: sampleRate)
    }
}

// MARK: - Spatial Soundscape Engine Coordinator

@MainActor
final class SpatialSoundscapeEngine: NSObject, ObservableObject, ARSessionDelegate {
    // Instrument Controls
    @Published var mode: SoundscapeMode = .motionSonification {
        didSet {
            syncConfigSnapshot()
            if oldValue != mode {
                reconfigureARSessionForCurrentMode()
            }
        }
    }
    @Published var sonificationStyle: SonificationStyle = .musical { didSet { syncConfigSnapshot() } }
    @Published var selectedEngine: SynthEngineType = .ambientPad { didSet { syncConfigSnapshot() } }
    @Published var scale: MusicalScale = .pentatonic { didSet { syncConfigSnapshot() } }
    @Published var rootSemitone: Int = 0 { didSet { syncConfigSnapshot() } }
    @Published var customPitchClasses: Set<Int> = [0, 2, 4, 7, 9] { didSet { syncConfigSnapshot() } }
    @Published var pitchQuantizeAmount: Float = 0.85 { didSet { syncConfigSnapshot() } }
    @Published var thereminRangeMeters: Float = 0.34 { didSet { syncConfigSnapshot() } }
    @Published var autoEvolveHarmony: Bool = true { didSet { syncConfigSnapshot() } }
    @Published var expressionCameraSource: ExpressionCameraSource = .frontTrueDepth {
        didSet {
            syncConfigSnapshot()
            if mode == .expression && oldValue != expressionCameraSource {
                reconfigureARSessionForCurrentMode()
            }
        }
    }
    @Published var useFrontTrueDepthForHands: Bool = true {
        didSet {
            syncConfigSnapshot()
            if mode == .dualHandTheremin && oldValue != useFrontTrueDepthForHands {
                reconfigureARSessionForCurrentMode()
            }
        }
    }
    @Published var handChannels: [HandChannelConfig] = HandChannelConfig.defaultChannels { didSet { syncConfigSnapshot() } }
    @Published var arpeggiator = ArpeggiatorConfig() { didSet { syncConfigSnapshot() } }
    @Published var swishEnabled: Bool = true { didSet { syncConfigSnapshot() } }
    @Published var lastSwishDirection: Float = 0
    @Published var tinyMovementBoost: Float = 1.8 { didSet { syncTinyBoost() } }
    @Published var layers: [SoundscapeLayerConfig] = SoundscapeLayerConfig.defaultLayers { didSet { syncConfigSnapshot() } }
    @Published var effects: AudioEffectsRack = .musicalDefault { didSet { syncConfigSnapshot() } }

    // Session & UX Toggles
    @Published var isMuted: Bool = false { didSet { syncConfigSnapshot() } }
    @Published var isAudioRunning: Bool = false
    @Published var showCameraFeed: Bool = true
    @Published var autoFlipThereminEnabled: Bool = true
    @Published var isUpsideDownThereminActive: Bool = false
    @Published var statusBanner: String = "Sweep or wave in space — chords & layers evolve with you"

    // Live UI Telemetry (updated at 30 Hz from real-time pipeline)
    @Published var motionSnapshot = MotionAnalysisSnapshot()
    @Published var handSnapshot = HandTrackingSnapshot()
    @Published var orchestraVoices: [OrchestraVoiceTelemetry] = []
    @Published var expressionState = ExpressionState()
    @Published var activeFrequencyHz: Float = 0
    @Published var activeNoteLabel: String = "—"
    @Published var currentChordLabel: String = "Cmaj9"
    @Published var conductingLabel: String = ""
    @Published var waveformSamples: [Float] = Array(repeating: 0, count: 64)
    @Published var meterLeft: Float = 0
    @Published var meterRight: Float = 0

    let isLiDARSupported: Bool = {
        #if !targetEnvironment(simulator)
        return ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
            || ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth)
        #else
        return false
        #endif
    }()

    let isTrueDepthSupported: Bool = {
        #if !targetEnvironment(simulator)
        return ARFaceTrackingConfiguration.isSupported
        #else
        return false
        #endif
    }()

    let arSession = ARSession()
    nonisolated private let bridge = SoundscapePipelineBridge(sampleRate: 44100.0)

    private var audioEngine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private let motionManager = CMMotionManager()
    private var isRunningSession = false

    // CoreMotion flip hysteresis
    private var previousModeBeforeFlip: SoundscapeMode?
    private var upsideDownSince: TimeInterval?
    private var uprightSince: TimeInterval?
    private var uiRefreshTimer: Timer?

    override init() {
        super.init()
        bridge.isTrueDepthSupportedFlag = isTrueDepthSupported
        arSession.delegate = self
        syncConfigSnapshot()
    }

    func start() {
        UIApplication.shared.isIdleTimerDisabled = true
        bridge.lock.lock()
        bridge.sessionStartTime = Date().timeIntervalSinceReferenceDate
        bridge.lock.unlock()
        bridge.motionAnalyzer.reset()
        bridge.handTracker.reset()
        bridge.expressionTracker.reset()
        isRunningSession = true
        startAudioEngine()
        reconfigureARSessionForCurrentMode()
        startCoreMotion()
        startUITimer()
    }

    func stop() {
        isRunningSession = false
        uiRefreshTimer?.invalidate()
        uiRefreshTimer = nil
        motionManager.stopDeviceMotionUpdates()
        arSession.pause()
        stopAudioEngine()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func toggleMute() {
        isMuted.toggle()
    }

    /// Enables interactive 1–4 finger touch control (works in Simulator and tactile on-device play).
    func updateTouches(_ points: [CGPoint], canvasSize: CGSize) {
        let w = max(1, Float(canvasSize.width))
        let h = max(1, Float(canvasSize.height))
        let maxRange = max(0.20, thereminRangeMeters)

        let mapped: [TrackedHandState] = points.prefix(4).enumerated().map { idx, pt in
            let nx = max(0, min(1, Float(pt.x) / w))
            let ny = max(0, min(1, Float(pt.y) / h))
            let dist = 0.07 + (1.0 - nx) * (maxRange - 0.07)
            return TrackedHandState(
                slotIndex: idx,
                detected: true,
                screenPosition: SIMD2<Float>(nx, ny),
                distanceMeters: dist,
                heightNormalized: max(0, min(1, 1.0 - ny)),
                velocity: 0.45,
                acceleration: 1.2,
                pinchOpenness: max(0, min(1, 1.0 - ny))
            )
        }

        bridge.lock.lock()
        bridge.touchHands = mapped
        bridge.touchPrimary = mapped.first
        bridge.touchSecondary = mapped.count > 1 ? mapped[1] : nil
        bridge.lock.unlock()

        if !isLiDARSupported || !mapped.isEmpty {
            pushTouchFallbackAudio()
        }
    }

    // MARK: - Private Sync Helpers

    private func syncConfigSnapshot() {
        let snap = SoundscapeMappingBuilder.ConfigSnapshot(
            mode: mode,
            sonificationStyle: sonificationStyle,
            selectedEngine: selectedEngine,
            scale: scale,
            rootSemitone: rootSemitone,
            customPitchClasses: customPitchClasses,
            pitchQuantizeAmount: pitchQuantizeAmount,
            thereminRangeMeters: thereminRangeMeters,
            autoEvolveHarmony: autoEvolveHarmony,
            expressionCameraSource: expressionCameraSource,
            useFrontTrueDepthForHands: useFrontTrueDepthForHands,
            handChannels: handChannels,
            layers: layers,
            effects: effects,
            arpeggiator: arpeggiator,
            swishEnabled: swishEnabled,
            isMuted: isMuted
        )
        bridge.lock.lock()
        bridge.configSnapshot = snap
        bridge.lock.unlock()

        if !isLiDARSupported {
            pushTouchFallbackAudio()
        }
    }

    private func syncTinyBoost() {
        bridge.lock.lock()
        bridge.sharedTinyBoost = tinyMovementBoost
        bridge.lock.unlock()
    }

    private func pushTouchFallbackAudio() {
        bridge.lock.lock()
        let tp = bridge.touchPrimary
        let ts = bridge.touchSecondary
        let th = bridge.touchHands
        let startTime = bridge.sessionStartTime
        bridge.lock.unlock()

        let elapsed = max(0, Date().timeIntervalSinceReferenceDate - startTime)
        var motion = MotionAnalysisSnapshot()
        if let tp, tp.detected {
            motion.motionMagnitude = 0.65
            motion.rawMagnitude = 0.55
            motion.motionSpeed = 0.9
            motion.motionSmoothness = 0.85
            motion.proximityMeters = tp.distanceMeters
            motion.motionDirection = SIMD2<Float>((tp.screenPosition.x - 0.5) * 2.0, (0.5 - tp.screenPosition.y) * 2.0)
            motion.harmonicComplexity = 0.65
            let targetZone: SpatialZone = tp.screenPosition.x < 0.35 ? .left : (tp.screenPosition.x > 0.65 ? .right : .center)
            for z in SpatialZone.allCases {
                let isHit = (z == targetZone) || (z == .near && tp.distanceMeters < 0.22) || (z == .far && tp.distanceMeters >= 0.22)
                motion.zones[z] = ZoneMotionMetrics(
                    energy: isHit ? 0.78 : 0.06,
                    proximityMeters: tp.distanceMeters,
                    velocity: isHit ? 1.1 : 0.1,
                    verticalCenter: tp.heightNormalized,
                    centroid: tp.screenPosition
                )
            }
        }

        let syntheticOrchestra: [OrchestraVoiceTelemetry] = [
            OrchestraVoiceTelemetry(id: "sim-desk", role: .desk, label: "Desk · Bell Tones", screenPosition: SIMD2<Float>(0.50, 0.58), azimuth: 0.0, distanceMeters: 1.1, energy: tp != nil ? 0.78 : 0.42, frequencyHz: OrchestraRole.desk.baseFrequencyHz),
            OrchestraVoiceTelemetry(id: "sim-wall", role: .wall, label: "Wall · Ambient Pad", screenPosition: SIMD2<Float>(0.20, 0.42), azimuth: -0.6, distanceMeters: 2.1, energy: 0.24, frequencyHz: OrchestraRole.wall.baseFrequencyHz),
            OrchestraVoiceTelemetry(id: "sim-chair", role: .chair, label: "Chair · Warm Bass", screenPosition: SIMD2<Float>(0.78, 0.55), azimuth: 0.55, distanceMeters: 1.6, energy: 0.18, frequencyHz: OrchestraRole.chair.baseFrequencyHz)
        ]

        bridge.lock.lock()
        let cfg = bridge.configSnapshot
        bridge.impulseCounter &+= 1
        let imp = bridge.impulseCounter
        bridge.latestMotion = motion
        if cfg.mode == .environmentalOrchestra && bridge.latestOrchestra.isEmpty {
            bridge.latestOrchestra = syntheticOrchestra
        }
        let orch = bridge.latestOrchestra
        bridge.lock.unlock()

        let mapped = SoundscapeMappingBuilder.buildControlPacket(
            config: cfg,
            motion: motion,
            hands: bridge.handTracker.currentSnapshot(),
            orchestraVoices: orch,
            expression: bridge.expressionTracker.currentState(),
            sessionElapsed: elapsed,
            touchPrimary: tp,
            touchSecondary: ts,
            touchHands: th,
            impulseID: imp
        )
        bridge.dsp.updateControl(mapped.packet)
        activeFrequencyHz = mapped.activeFrequencyHz
        activeNoteLabel = mapped.activeNoteLabel
        currentChordLabel = mapped.chordName
        conductingLabel = mapped.conductingLabel
        if cfg.mode == .environmentalOrchestra {
            orchestraVoices = orch
        }
    }

    // MARK: - AVAudioEngine Low-Latency Setup

    private func startAudioEngine() {
        stopAudioEngine()

        do {
            let avSession = AVAudioSession.sharedInstance()
            try avSession.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try avSession.setPreferredSampleRate(44100.0)
            try avSession.setPreferredIOBufferDuration(0.005)
            try avSession.setActive(true)
        } catch {
            statusBanner = "Audio setup note: \(error.localizedDescription)"
        }

        let engine = AVAudioEngine()
        let hwFormat = engine.outputNode.outputFormat(forBus: 0)
        let targetSR = (hwFormat.sampleRate > 8000 && abs(hwFormat.sampleRate - Double(bridge.dsp.sampleRate)) < 100)
            ? hwFormat.sampleRate
            : Double(bridge.dsp.sampleRate)

        guard let renderFormat = AVAudioFormat(standardFormatWithSampleRate: targetSR, channels: 2) else {
            return
        }

        let dspRef = bridge.dsp
        let node = AVAudioSourceNode(format: renderFormat) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard abl.count >= 2,
                  let leftPtr = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let rightPtr = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                if let first = abl.first?.mData?.assumingMemoryBound(to: Float.self) {
                    memset(first, 0, Int(frameCount) * MemoryLayout<Float>.stride)
                }
                return noErr
            }
            dspRef.render(frameCount: Int(frameCount), left: leftPtr, right: rightPtr)
            return noErr
        }

        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: renderFormat)
        engine.mainMixerNode.outputVolume = 1.0

        do {
            try engine.start()
            self.audioEngine = engine
            self.sourceNode = node
            self.isAudioRunning = true
        } catch {
            self.isAudioRunning = false
            statusBanner = "Audio engine failed: \(error.localizedDescription)"
        }
    }

    private func stopAudioEngine() {
        audioEngine?.stop()
        if let node = sourceNode {
            audioEngine?.detach(node)
        }
        sourceNode = nil
        audioEngine = nil
        isAudioRunning = false
    }

    // MARK: - ARKit Dynamic Switching (World LiDAR vs Front TrueDepth)

    private func reconfigureARSessionForCurrentMode() {
        guard isRunningSession else { return }
        bridge.expressionTracker.reset()
        bridge.handTracker.reset()

        #if !targetEnvironment(simulator)
        let wantsFrontFace = ((mode == .expression && expressionCameraSource == .frontTrueDepth)
            || (mode == .dualHandTheremin && useFrontTrueDepthForHands))
            && isTrueDepthSupported

        if wantsFrontFace {
            let faceConfig = ARFaceTrackingConfiguration()
            faceConfig.maximumNumberOfTrackedFaces = 1
            arSession.run(faceConfig, options: [.resetTracking, .removeExistingAnchors])
            statusBanner = mode == .dualHandTheremin
                ? "TrueDepth 4-Hand Active — hold up 1 to 4 hands + smile/mouth controls"
                : "TrueDepth Face Active — smile (Major), frown (Minor), open mouth (Filter)"
            return
        }

        guard ARWorldTrackingConfiguration.isSupported else {
            statusBanner = "Touch the glowing field to play Spatial Soundscape"
            return
        }

        let config = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            config.frameSemantics.insert(.smoothedSceneDepth)
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        }
        config.planeDetection = [.horizontal, .vertical]
        config.environmentTexturing = .none
        arSession.run(config, options: [.resetTracking, .removeExistingAnchors])

        if mode == .expression {
            statusBanner = "Point rear camera at someone — arms, posture & smile shape the music"
        } else {
            statusBanner = mode.subtitle
        }
        #else
        statusBanner = "Simulator Pad Active — drag 1 or 2 fingers on canvas to perform"
        #endif
    }

    // MARK: - CoreMotion Upside-Down Theremin Detection

    private func startCoreMotion() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 0.08
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self, let data else { return }
            let now = data.timestamp
            let gy = data.gravity.y // +1.0 = phone held upside down

            guard self.autoFlipThereminEnabled, self.mode != .expression else {
                if self.isUpsideDownThereminActive {
                    self.isUpsideDownThereminActive = false
                    if let prev = self.previousModeBeforeFlip {
                        self.mode = prev
                        self.previousModeBeforeFlip = nil
                    }
                }
                return
            }

            if gy > 0.72 {
                self.uprightSince = nil
                if !self.isUpsideDownThereminActive {
                    if let since = self.upsideDownSince {
                        if now - since > 0.35 {
                            if self.mode != .theremin && self.mode != .dualHandTheremin {
                                self.previousModeBeforeFlip = self.mode
                                self.mode = .theremin
                            }
                            self.isUpsideDownThereminActive = true
                            self.statusBanner = "Upside-Down Theremin Active — play within 1 ft of LiDAR"
                        }
                    } else {
                        self.upsideDownSince = now
                    }
                }
            } else if gy < 0.32 {
                self.upsideDownSince = nil
                if self.isUpsideDownThereminActive {
                    if let since = self.uprightSince {
                        if now - since > 0.50 {
                            self.isUpsideDownThereminActive = false
                            if let prev = self.previousModeBeforeFlip {
                                self.mode = prev
                                self.previousModeBeforeFlip = nil
                            }
                            self.statusBanner = "Returned to \(self.mode.rawValue) Mode"
                        }
                    } else {
                        self.uprightSince = now
                    }
                }
            }
        }
    }

    // MARK: - 30 Hz UI Telemetry Pump

    private func startUITimer() {
        uiRefreshTimer?.invalidate()
        uiRefreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.bridge.lock.lock()
                let m = self.bridge.latestMotion
                let orch = self.bridge.latestOrchestra
                let freq = self.bridge.latestHeadlineFreq
                let note = self.bridge.latestHeadlineNote
                let chord = self.bridge.latestChordName
                let conduct = self.bridge.latestConductingLabel
                let swishDir: Float = (CFAbsoluteTimeGetCurrent() - self.bridge.lastSwishWallTime) < 0.45
                    ? self.bridge.lastSwishDir
                    : 0
                self.bridge.lock.unlock()

                let audioTel = self.bridge.dsp.snapshotTelemetry()
                self.motionSnapshot = m
                self.handSnapshot = self.bridge.handTracker.currentSnapshot()
                self.expressionState = self.bridge.expressionTracker.currentState()
                self.orchestraVoices = orch
                self.activeFrequencyHz = freq
                self.activeNoteLabel = note
                self.currentChordLabel = chord
                self.conductingLabel = conduct
                self.lastSwishDirection = swishDir
                self.waveformSamples = audioTel.waveform
                self.meterLeft = audioTel.meterLeft
                self.meterRight = audioTel.meterRight

                if !self.isLiDARSupported && self.arpeggiator.enabled {
                    self.pushTouchFallbackAudio()
                }
            }
        }
    }

    // MARK: - ARSessionDelegate (nonisolated, real-time)

    nonisolated func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        updateAnchorRegistry(anchors)
    }

    nonisolated func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        updateAnchorRegistry(anchors)
    }

    nonisolated func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        bridge.lock.lock()
        for a in anchors {
            bridge.latestAnchors.removeValue(forKey: a.identifier)
        }
        bridge.lock.unlock()
    }

    nonisolated private func updateAnchorRegistry(_ anchors: [ARAnchor]) {
        bridge.lock.lock()
        let camTransform = bridge.lastCameraTransform
        bridge.lock.unlock()

        var additions: [UUID: LiDARMotionAnalyzer.RawOrchestraAnchor] = [:]
        for anchor in anchors {
            #if !targetEnvironment(simulator)
            if let face = anchor as? ARFaceAnchor {
                bridge.expressionTracker.updateFromFaceAnchor(face, cameraTransform: camTransform)
                continue
            }
            #endif

            if let plane = anchor as? ARPlaneAnchor {
                let role: OrchestraRole
                switch plane.classification {
                case .wall, .window, .door: role = .wall
                case .floor, .ceiling: role = .floor
                case .table: role = .desk
                case .seat: role = .chair
                default: role = .object
                }
                let c4 = plane.transform * SIMD4<Float>(plane.center.x, plane.center.y, plane.center.z, 1.0)
                additions[plane.identifier] = LiDARMotionAnalyzer.RawOrchestraAnchor(
                    id: plane.identifier,
                    role: role,
                    label: "\(role.rawValue) · \(role.instrumentLabel)",
                    worldCenter: SIMD3<Float>(c4.x, c4.y, c4.z),
                    extent: SIMD3<Float>(plane.planeExtent.width, 0.05, plane.planeExtent.height)
                )
            } else if let mesh = anchor as? ARMeshAnchor {
                let pos = SIMD3<Float>(mesh.transform.columns.3.x, mesh.transform.columns.3.y, mesh.transform.columns.3.z)
                if additions[mesh.identifier] == nil {
                    additions[mesh.identifier] = LiDARMotionAnalyzer.RawOrchestraAnchor(
                        id: mesh.identifier,
                        role: .object,
                        label: "Object · \(OrchestraRole.object.instrumentLabel)",
                        worldCenter: pos,
                        extent: SIMD3<Float>(0.5, 0.5, 0.5)
                    )
                }
            }
        }
        guard !additions.isEmpty else { return }
        bridge.lock.lock()
        for (k, v) in additions {
            bridge.latestAnchors[k] = v
        }
        bridge.lock.unlock()
    }

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth
        let camTransform = frame.camera.transform
        let camPos = SIMD3<Float>(camTransform.columns.3.x, camTransform.columns.3.y, camTransform.columns.3.z)
        let camForward = -SIMD3<Float>(camTransform.columns.2.x, camTransform.columns.2.y, camTransform.columns.2.z)

        bridge.lock.lock()
        let cfg = bridge.configSnapshot
        let boost = bridge.sharedTinyBoost
        let elapsed = max(0, Date().timeIntervalSinceReferenceDate - bridge.sessionStartTime)
        bridge.lastCameraTransform = camTransform
        let camDelta: Float
        if let prev = bridge.lastCameraPosition {
            camDelta = simd_dot(camPos - prev, camForward)
        } else {
            camDelta = 0
        }
        bridge.lastCameraPosition = camPos
        bridge.lock.unlock()

        let grid: [Float]
        if let depthData {
            grid = bridge.motionAnalyzer.extractPortraitDepthGrid(
                from: depthData.depthMap,
                confidenceBuffer: depthData.confidenceMap
            )
        } else {
            grid = []
        }

        let motion = bridge.motionAnalyzer.processDepthGrid(
            grid,
            width: bridge.motionAnalyzer.gridWidth,
            height: bridge.motionAnalyzer.gridHeight,
            timestamp: frame.timestamp,
            cameraForwardDelta: -camDelta,
            tinyMovementGain: boost
        )

        let isFrontFace = ((cfg.mode == .expression && cfg.expressionCameraSource == .frontTrueDepth)
            || (cfg.mode == .dualHandTheremin && cfg.useFrontTrueDepthForHands))
            && bridge.isTrueDepthSupportedFlag

        if cfg.mode == .theremin || cfg.mode == .dualHandTheremin || (cfg.mode == .expression && isFrontFace) {
            bridge.handTracker.submitFrame(
                pixelBuffer: frame.capturedImage,
                depthBuffer: depthData?.depthMap,
                capturedDepthData: isFrontFace ? frame.capturedDepthData : nil,
                fallbackGrid: grid,
                gridWidth: bridge.motionAnalyzer.gridWidth,
                gridHeight: bridge.motionAnalyzer.gridHeight,
                timestamp: frame.timestamp,
                maxHandCount: cfg.mode == .theremin ? 1 : 4,
                isFrontCamera: isFrontFace,
                maxRangeMeters: cfg.thereminRangeMeters
            )
        } else if cfg.mode == .expression && cfg.expressionCameraSource == .rearPerson {
            bridge.expressionTracker.submitRearPersonFrame(
                pixelBuffer: frame.capturedImage,
                depthBuffer: depthData?.depthMap,
                timestamp: frame.timestamp
            )
        }

        var orchVoices: [OrchestraVoiceTelemetry] = []
        if cfg.mode == .environmentalOrchestra {
            submitPersonDetectionIfNeeded(
                pixelBuffer: frame.capturedImage,
                camTransform: camTransform,
                proximity: motion.proximityMeters,
                timestamp: frame.timestamp
            )

            bridge.lock.lock()
            let dt = Float(max(1.0 / 60.0, frame.timestamp - bridge.lastOrchestraUpdate))
            bridge.lastOrchestraUpdate = frame.timestamp
            var anchorList = Array(bridge.latestAnchors.values)
            if let person = bridge.detectedPersonAnchor {
                anchorList.append(person)
            } else if motion.motionMagnitude > 0.16 && motion.proximityMeters < 2.2 {
                let inFront = camPos + camForward * motion.proximityMeters
                anchorList.append(
                    LiDARMotionAnalyzer.RawOrchestraAnchor(
                        id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                        role: .person,
                        label: "Person · Lead Choir",
                        worldCenter: inFront,
                        extent: SIMD3<Float>(0.5, 1.4, 0.4)
                    )
                )
            }
            bridge.lock.unlock()

            orchVoices = bridge.motionAnalyzer.updateOrchestraAnchors(anchorList, cameraTransform: camTransform, dt: dt)
        }

        let hands = bridge.handTracker.currentSnapshot()
        let expr = bridge.expressionTracker.currentState()

        bridge.lock.lock()
        let handSwipeX: Float
        if hands.primaryHand.detected {
            let nowT = frame.timestamp
            if let prevX = bridge.previousHandX {
                let hdt = max(1.0 / 60.0, Float(nowT - bridge.previousHandTime))
                handSwipeX = (hands.primaryHand.screenPosition.x - prevX) / hdt
            } else {
                handSwipeX = 0
            }
            bridge.previousHandX = hands.primaryHand.screenPosition.x
            bridge.previousHandTime = nowT
        } else {
            bridge.previousHandX = nil
            handSwipeX = 0
        }

        if motion.motionMagnitude > 0.28 && (frame.timestamp - bridge.lastImpulseAt) > 0.14 {
            bridge.impulseCounter &+= 1
            bridge.lastImpulseAt = frame.timestamp
        }

        // Detect crisp fast horizontal movement (Body swipe, Hand swipe, or LiDAR horizontal sweep) -> Stereo Swish
        let lidarSwipeX = motion.motionSpeed > 0.55 ? motion.motionDirection.x * motion.motionSpeed : 0
        let bodySwipeX = expr.poseAngles.swipeVelocityX
        let strongestSwipe: Float
        if abs(bodySwipeX) >= abs(handSwipeX) && abs(bodySwipeX) >= abs(lidarSwipeX) {
            strongestSwipe = bodySwipeX
        } else if abs(handSwipeX) >= abs(lidarSwipeX) {
            strongestSwipe = handSwipeX
        } else {
            strongestSwipe = lidarSwipeX
        }

        if cfg.swishEnabled && abs(strongestSwipe) > 0.85 && (frame.timestamp - bridge.lastSwishAt) > 0.40 {
            bridge.swishCounter &+= 1
            bridge.lastSwishAt = frame.timestamp
            bridge.lastSwishWallTime = CFAbsoluteTimeGetCurrent()
            bridge.lastSwishDir = strongestSwipe >= 0 ? 1.0 : -1.0
            bridge.lastSwishIntensity = min(1.0, (abs(strongestSwipe) - 0.7) / 1.8)
        }
        let sID = bridge.swishCounter
        let sDir = bridge.lastSwishDir
        let sInt = bridge.lastSwishIntensity

        let imp = bridge.impulseCounter
        bridge.latestMotion = motion
        if cfg.mode == .environmentalOrchestra {
            bridge.latestOrchestra = orchVoices
        }
        let tp = bridge.touchPrimary
        let ts = bridge.touchSecondary
        let th = bridge.touchHands
        bridge.lock.unlock()

        let mapped = SoundscapeMappingBuilder.buildControlPacket(
            config: cfg,
            motion: motion,
            hands: hands,
            orchestraVoices: orchVoices,
            expression: expr,
            sessionElapsed: elapsed,
            touchPrimary: tp,
            touchSecondary: ts,
            touchHands: th,
            impulseID: imp,
            swishID: sID,
            swishDirection: sDir,
            swishIntensity: sInt
        )
        bridge.dsp.updateControl(mapped.packet)

        bridge.lock.lock()
        bridge.latestHeadlineFreq = mapped.activeFrequencyHz
        bridge.latestHeadlineNote = mapped.activeNoteLabel
        bridge.latestChordName = mapped.chordName
        bridge.latestConductingLabel = mapped.conductingLabel
        bridge.lock.unlock()
    }

    nonisolated private func submitPersonDetectionIfNeeded(
        pixelBuffer: CVPixelBuffer,
        camTransform: simd_float4x4,
        proximity: Float,
        timestamp: TimeInterval
    ) {
        bridge.lock.lock()
        if bridge.isCheckingPerson || (timestamp - bridge.lastPersonCheckAt) < 0.22 {
            bridge.lock.unlock()
            return
        }
        bridge.isCheckingPerson = true
        bridge.lastPersonCheckAt = timestamp
        bridge.lock.unlock()

        let camPos = SIMD3<Float>(camTransform.columns.3.x, camTransform.columns.3.y, camTransform.columns.3.z)
        let camForward = -SIMD3<Float>(camTransform.columns.2.x, camTransform.columns.2.y, camTransform.columns.2.z)
        let camRight = SIMD3<Float>(camTransform.columns.0.x, camTransform.columns.0.y, camTransform.columns.0.z)
        let clampedDist = max(0.6, min(3.2, proximity))
        let fixedID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let bridgeRef = bridge

        bridge.personQueue.async {
            defer {
                bridgeRef.lock.lock()
                bridgeRef.isCheckingPerson = false
                bridgeRef.lock.unlock()
            }

            let req = VNDetectHumanRectanglesRequest()
            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .right, options: [:])
            do {
                try handler.perform([req])
                if let first = req.results?.first {
                    let midX = Float(first.boundingBox.midX)
                    let panOffset = (midX - 0.5) * 1.4
                    let worldPos = camPos + camForward * clampedDist + camRight * (panOffset * clampedDist)
                    bridgeRef.lock.lock()
                    bridgeRef.detectedPersonAnchor = LiDARMotionAnalyzer.RawOrchestraAnchor(
                        id: fixedID,
                        role: .person,
                        label: "Person · Lead Choir",
                        worldCenter: worldPos,
                        extent: SIMD3<Float>(0.55, 1.65, 0.45)
                    )
                    bridgeRef.lock.unlock()
                    return
                }
            } catch {
                // Ignore transient Vision error
            }

            bridgeRef.lock.lock()
            bridgeRef.detectedPersonAnchor = nil
            bridgeRef.lock.unlock()
        }
    }
}
