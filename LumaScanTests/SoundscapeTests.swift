import XCTest
import simd
@testable import LumaScan

final class SoundscapeTests: XCTestCase {

    func testExponentialPitchMappingAndScaleQuantization() {
        let low = MusicalPitchMapper.exponentialFrequency(normalized: 0.0, minHz: 110.0, octaves: 3.0)
        let mid = MusicalPitchMapper.exponentialFrequency(normalized: 0.5, minHz: 110.0, octaves: 3.0)
        let high = MusicalPitchMapper.exponentialFrequency(normalized: 1.0, minHz: 110.0, octaves: 3.0)

        XCTAssertEqual(low, 110.0, accuracy: 0.01)
        XCTAssertEqual(mid, 110.0 * powf(2.0, 1.5), accuracy: 0.1)
        XCTAssertEqual(high, 880.0, accuracy: 0.1)

        // Check major-scale quantization (C Major: C=0, D=2, E=4, F=5, G=7, A=9, B=11)
        // C#4 is ~277.18 Hz; quantized to C Major (root 0) should snap to C4 (~261.63) or D4 (~293.66)
        let cSharp4: Float = 277.18
        let snapped = MusicalPitchMapper.mapFrequency(
            cSharp4,
            scale: .major,
            rootSemitone: 0,
            customPitchClasses: [],
            quantizeAmount: 1.0
        )
        let snappedMIDI = Int(round(MusicalPitchMapper.frequencyToMIDI(snapped)))
        let pitchClass = ((snappedMIDI % 12) + 12) % 12
        XCTAssertTrue([0, 2, 4, 5, 7, 9, 11].contains(pitchClass), "Expected quantized C-major pitch class, got \(pitchClass)")

        // Custom scale fallback when only G (7) is selected
        let customSnapped = MusicalPitchMapper.mapFrequency(
            440.0,
            scale: .custom,
            rootSemitone: 0,
            customPitchClasses: [7],
            quantizeAmount: 1.0
        )
        let customPC = ((Int(round(MusicalPitchMapper.frequencyToMIDI(customSnapped))) % 12) + 12) % 12
        XCTAssertEqual(customPC, 7)
    }

    func testMotionAnalyzerDetectsMovementZonesAndTinyAmplification() {
        let analyzer = LiDARMotionAnalyzer()
        let w = analyzer.gridWidth
        let h = analyzer.gridHeight
        let baseGrid = [Float](repeating: 2.0, count: w * h)

        _ = analyzer.processDepthGrid(baseGrid, width: w, height: h, timestamp: 0.0, tinyMovementGain: 1.0)

        // Subtle 7mm shift on left column of room (x < 0.35)
        var tinyGrid = baseGrid
        for gy in 0..<h {
            for gx in 0..<8 {
                tinyGrid[gy * w + gx] = 1.993
            }
        }

        let normalResult = analyzer.processDepthGrid(tinyGrid, width: w, height: h, timestamp: 1.0 / 30.0, tinyMovementGain: 1.0)

        // Reset and compare with tiny movement amplification = 4.0x on identical 7mm perturbation
        analyzer.reset()
        _ = analyzer.processDepthGrid(baseGrid, width: w, height: h, timestamp: 0.0, tinyMovementGain: 4.0)
        let amplifiedResult = analyzer.processDepthGrid(tinyGrid, width: w, height: h, timestamp: 1.0 / 30.0, tinyMovementGain: 4.0)

        XCTAssertGreaterThan(amplifiedResult.motionMagnitude, normalResult.motionMagnitude, "Tiny amplification should increase sensitivity to subtle mm motion")
        let leftEnergy = amplifiedResult.zones[.left]?.energy ?? 0
        let rightEnergy = amplifiedResult.zones[.right]?.energy ?? 0
        XCTAssertGreaterThan(leftEnergy, rightEnergy * 2.0 + 0.01, "Left-side movement should strongly localize to SpatialZone.left")
    }

    func testMotionAnalyzerFFTExtractsDominantPeriodicFrequency() {
        let analyzer = LiDARMotionAnalyzer()
        let w = analyzer.gridWidth
        let h = analyzer.gridHeight
        let targetHz: Float = 2.5
        let sampleRate: Double = 30.0

        var lastSnap = MotionAnalysisSnapshot()
        for frameIdx in 0..<96 {
            let t = Double(frameIdx) / sampleRate
            // Oscillate center depth at 2.5 Hz (well inside 0.25...8.5 Hz band)
            let depth = Float(1.2 + 0.22 * sin(2.0 * Double.pi * Double(targetHz) * t))
            var grid = [Float](repeating: 2.2, count: w * h)
            for gy in 6..<(h - 6) {
                for gx in 8..<(w - 8) {
                    grid[gy * w + gx] = depth
                }
            }
            lastSnap = analyzer.processDepthGrid(grid, width: w, height: h, timestamp: t, tinyMovementGain: 1.5)
        }

        XCTAssertGreaterThan(lastSnap.periodicityConfidence, 0.35, "Expected periodic motion confidence > 0.35")
        XCTAssertEqual(lastSnap.dominantMotionHz, targetHz, accuracy: 0.45, "Expected FFT peak near \(targetHz) Hz")
    }

    func testAllTenSynthEnginesProduceFiniteNonSilentStereoAudio() {
        let frameCount = 2048
        var left = [Float](repeating: 0, count: frameCount)
        var right = [Float](repeating: 0, count: frameCount)

        for (index, engineType) in SynthEngineType.allCases.enumerated() {
            let dsp = MultiVoiceSoundscapeDSP(sampleRate: 44100.0)
            var packet = DSPControlPacket()
            packet.bypassEffectsForRawMode = true
            packet.masterGain = 0.85

            var v0 = VoiceControlTarget()
            v0.active = true
            v0.engine = engineType
            v0.frequencyHz = 220.0
            v0.gain = 0.75
            v0.cutoffHz = 3600.0
            v0.timbre = 0.55
            v0.pan = 0.0
            v0.impulseID = UInt32(index + 1)
            v0.impulseStrength = 0.9
            packet[0] = v0

            dsp.updateControl(packet)
            left.withUnsafeMutableBufferPointer { lPtr in
                right.withUnsafeMutableBufferPointer { rPtr in
                    dsp.render(frameCount: frameCount, left: lPtr.baseAddress!, right: rPtr.baseAddress!)
                }
            }

            var sumSq: Float = 0
            for i in 0..<frameCount {
                XCTAssertTrue(left[i].isFinite && right[i].isFinite, "Non-finite sample in \(engineType.rawValue)")
                XCTAssertLessThanOrEqual(abs(left[i]), 1.0, "Left sample clipped in \(engineType.rawValue)")
                XCTAssertLessThanOrEqual(abs(right[i]), 1.0, "Right sample clipped in \(engineType.rawValue)")
                sumSq += left[i] * left[i] + right[i] * right[i]
            }
            let rms = sqrtf(sumSq / Float(frameCount * 2))
            XCTAssertGreaterThan(rms, 0.004, "Engine \(engineType.rawValue) produced near-silent audio (rms=\(rms))")
        }
    }

    func testAllTenAudioEffectsWithMotionModulationStayBounded() {
        let dsp = MultiVoiceSoundscapeDSP(sampleRate: 44100.0)
        var rack = AudioEffectsRack.musicalDefault
        for id in AudioEffectID.allCases {
            rack[id] = AudioEffectSlot(enabled: true, amount: 0.65, motionMod: 0.9)
        }

        var packet = DSPControlPacket()
        packet.effects = rack
        packet.bypassEffectsForRawMode = false
        packet.motionIntensity = 0.95
        packet.motionDirectionX = 0.65
        packet.masterGain = 0.9

        var v0 = VoiceControlTarget()
        v0.active = true
        v0.engine = .analogSynth
        v0.frequencyHz = 196.0
        v0.gain = 0.8
        v0.cutoffHz = 3200.0
        v0.pan = 0.5
        packet[0] = v0

        dsp.updateControl(packet)

        let frameCount = 4096
        var left = [Float](repeating: 0, count: frameCount)
        var right = [Float](repeating: 0, count: frameCount)
        left.withUnsafeMutableBufferPointer { lPtr in
            right.withUnsafeMutableBufferPointer { rPtr in
                dsp.render(frameCount: frameCount, left: lPtr.baseAddress!, right: rPtr.baseAddress!)
            }
        }

        var energy: Float = 0
        for i in 0..<frameCount {
            XCTAssertTrue(left[i].isFinite && right[i].isFinite)
            XCTAssertLessThanOrEqual(abs(left[i]), 1.0)
            XCTAssertLessThanOrEqual(abs(right[i]), 1.0)
            energy += abs(left[i]) + abs(right[i])
        }
        XCTAssertGreaterThan(energy / Float(frameCount * 2), 0.01)
    }

    func testRawRealityVsMusicalOutputStyleMapping() {
        var motion = MotionAnalysisSnapshot()
        motion.motionMagnitude = 0.5
        motion.rawMagnitude = 0.5
        motion.motionSpeed = 1.1
        motion.motionSmoothness = 0.8
        motion.proximityMeters = 1.27 // non-scale-aligned distance
        motion.harmonicComplexity = 0.6

        var rawConfig = SoundscapeMappingBuilder.ConfigSnapshot()
        rawConfig.mode = .motionSonification
        rawConfig.sonificationStyle = .rawReality
        rawConfig.scale = .pentatonic

        let rawOut = SoundscapeMappingBuilder.buildControlPacket(
            config: rawConfig,
            motion: motion,
            hands: HandTrackingSnapshot(),
            orchestraVoices: [],
            touchPrimary: nil,
            touchSecondary: nil,
            impulseID: 1
        )
        XCTAssertTrue(rawOut.packet.bypassEffectsForRawMode)
        XCTAssertTrue(rawOut.packet.voice0.active)
        XCTAssertFalse(rawOut.packet.voice2.active, "Raw Reality mode should not add artistic harmony pad")

        var musicalConfig = rawConfig
        musicalConfig.sonificationStyle = .musical
        musicalConfig.pitchQuantizeAmount = 1.0
        musicalConfig.autoEvolveHarmony = false

        let musicalOut = SoundscapeMappingBuilder.buildControlPacket(
            config: musicalConfig,
            motion: motion,
            hands: HandTrackingSnapshot(),
            orchestraVoices: [],
            touchPrimary: nil,
            touchSecondary: nil,
            impulseID: 1
        )
        XCTAssertFalse(musicalOut.packet.bypassEffectsForRawMode)
        XCTAssertTrue(musicalOut.packet.voice0.active)
        XCTAssertTrue(musicalOut.packet.voice2.active, "Musical mode should include companion shimmer voice")
        // Quantized note pitch should be aligned cleanly to a MIDI integer in C pentatonic [0, 2, 4, 7, 9]
        let midi = MusicalPitchMapper.frequencyToMIDI(musicalOut.activeFrequencyHz)
        let pc = ((Int(round(midi)) % 12) + 12) % 12
        XCTAssertTrue([0, 2, 4, 7, 9].contains(pc))
    }

    func testHarmonicProgressionEvolvesChordsAndAdaptsToMood() {
        let step0 = HarmonicProgressionEngine.currentChord(
            at: 0.0,
            autoEvolve: true,
            mood: .neutral,
            baseRoot: 0,
            lockedScale: .pentatonic
        )
        let step1 = HarmonicProgressionEngine.currentChord(
            at: 8.5,
            autoEvolve: true,
            mood: .neutral,
            baseRoot: 0,
            lockedScale: .pentatonic
        )
        let laterCycle = HarmonicProgressionEngine.currentChord(
            at: 48.0,
            autoEvolve: true,
            mood: .neutral,
            baseRoot: 0,
            lockedScale: .pentatonic
        )

        XCTAssertNotEqual(step0.name, step1.name, "Chord progression should evolve smoothly over time")
        XCTAssertNotEqual(step0.rootSemitone, laterCycle.rootSemitone, "Longer cycles should modulate keys rather than repeating endlessly")

        let happy = HarmonicProgressionEngine.currentChord(at: 0, autoEvolve: true, mood: .brightMajor, baseRoot: 0, lockedScale: .major)
        let sad = HarmonicProgressionEngine.currentChord(at: 0, autoEvolve: true, mood: .deepMinor, baseRoot: 0, lockedScale: .minor)
        XCTAssertNotEqual(happy.name, sad.name)
        XCTAssertEqual(happy.mood, .brightMajor)
        XCTAssertEqual(sad.mood, .deepMinor)
    }

    func testThereminOneFootSensitivityAndDualHandDepthBlobs() {
        let w = 32
        let h = 24
        var grid = [Float](repeating: 2.5, count: w * h)

        // Simulate left hand at ~28cm (cols 3...8) and right hand at ~18cm (cols 22...27)
        for gy in 8..<15 {
            for gx in 3..<9 {
                grid[gy * w + gx] = 0.28
            }
            for gx in 22..<28 {
                grid[gy * w + gx] = 0.18
            }
        }

        let blobs = HandThereminTracker.extractDualDepthBlobs(
            fallbackGrid: grid,
            gridWidth: w,
            gridHeight: h,
            maxRangeMeters: 0.48
        )
        XCTAssertNotNil(blobs.leftHand, "Left close-range hand should be detected")
        XCTAssertNotNil(blobs.rightHand, "Right close-range hand should be detected")

        var cfg = SoundscapeMappingBuilder.ConfigSnapshot()
        cfg.mode = .dualHandTheremin
        cfg.thereminRangeMeters = 0.34 // ~1.1 ft max range
        cfg.autoEvolveHarmony = false
        cfg.scale = .chromatic
        cfg.pitchQuantizeAmount = 0.0

        let hands = HandTrackingSnapshot(
            primaryHand: blobs.rightHand!,
            secondaryHand: blobs.leftHand!,
            handCount: 2,
            usedDepthFallback: true
        )
        let outClose = SoundscapeMappingBuilder.buildControlPacket(
            config: cfg,
            motion: MotionAnalysisSnapshot(),
            hands: hands,
            orchestraVoices: [],
            touchPrimary: nil,
            touchSecondary: nil,
            impulseID: 1
        )
        XCTAssertTrue(outClose.packet.voice0.active)
        XCTAssertTrue(outClose.packet.voice1.active, "Second hand should activate choir harmony layer")
        XCTAssertGreaterThan(outClose.activeFrequencyHz, 350.0, "18cm inside 34cm 1-foot Theremin range should reach high playable pitch")
    }

    func testExpressionModeSmileMajorFrownMinorAndMouthFilter() {
        var cfg = SoundscapeMappingBuilder.ConfigSnapshot()
        cfg.mode = .expression
        cfg.autoEvolveHarmony = true

        let smilingClosed = ExpressionState(
            detected: true,
            source: .frontTrueDepth,
            smileAmount: 0.85,
            frownAmount: 0.0,
            mouthOpenAmount: 0.05,
            browRaiseAmount: 0.2,
            headTilt: 0.0,
            distanceMeters: 0.45,
            armSpread: 0,
            armHeight: 0.5,
            bodyEnergy: 0.3,
            moodLabel: "Radiant · Major"
        )
        let frowningOpen = ExpressionState(
            detected: true,
            source: .frontTrueDepth,
            smileAmount: 0.0,
            frownAmount: 0.85,
            mouthOpenAmount: 0.90,
            browRaiseAmount: 0.1,
            headTilt: 0.0,
            distanceMeters: 0.45,
            armSpread: 0,
            armHeight: 0.5,
            bodyEnergy: 0.4,
            moodLabel: "Dramatic · Minor"
        )

        let outSmile = SoundscapeMappingBuilder.buildControlPacket(
            config: cfg,
            motion: MotionAnalysisSnapshot(),
            hands: HandTrackingSnapshot(),
            orchestraVoices: [],
            expression: smilingClosed,
            sessionElapsed: 0,
            touchPrimary: nil,
            touchSecondary: nil,
            impulseID: 1
        )
        let outFrown = SoundscapeMappingBuilder.buildControlPacket(
            config: cfg,
            motion: MotionAnalysisSnapshot(),
            hands: HandTrackingSnapshot(),
            orchestraVoices: [],
            expression: frowningOpen,
            sessionElapsed: 0,
            touchPrimary: nil,
            touchSecondary: nil,
            impulseID: 2
        )

        XCTAssertTrue(outSmile.chordName.contains("maj"), "Smiling should select a bright Major chord (\(outSmile.chordName))")
        XCTAssertTrue(outFrown.chordName.contains("m9") || outFrown.chordName.contains("m"), "Frowning should shift into Minor harmony (\(outFrown.chordName))")
        XCTAssertGreaterThan(outFrown.packet.voice1.cutoffHz, outSmile.packet.voice1.cutoffHz * 2.0, "Open mouth should sweep vocal filter cutoff significantly wider")
        XCTAssertGreaterThan(outFrown.packet.voice1.gain, outSmile.packet.voice1.gain, "Open mouth should swell expression volume")
        XCTAssertTrue(outFrown.packet.voice3.active, "Frown should activate deep minor drone voice")
    }

    func testFourHandAutoDetectControlsFourSweepingChannelsAndFaceHarmony() {
        var cfg = SoundscapeMappingBuilder.ConfigSnapshot()
        cfg.mode = .dualHandTheremin
        cfg.useFrontTrueDepthForHands = true
        cfg.autoEvolveHarmony = true
        cfg.thereminRangeMeters = 0.36

        let fourHands: [TrackedHandState] = [
            TrackedHandState(slotIndex: 0, detected: true, screenPosition: SIMD2<Float>(0.12, 0.70), distanceMeters: 0.30, heightNormalized: 0.30, velocity: 0.3, acceleration: 1.0, pinchOpenness: 0.4),
            TrackedHandState(slotIndex: 1, detected: true, screenPosition: SIMD2<Float>(0.38, 0.45), distanceMeters: 0.24, heightNormalized: 0.55, velocity: 0.5, acceleration: 1.4, pinchOpenness: 0.6),
            TrackedHandState(slotIndex: 2, detected: true, screenPosition: SIMD2<Float>(0.64, 0.30), distanceMeters: 0.18, heightNormalized: 0.70, velocity: 0.8, acceleration: 2.0, pinchOpenness: 0.7),
            TrackedHandState(slotIndex: 3, detected: true, screenPosition: SIMD2<Float>(0.88, 0.20), distanceMeters: 0.12, heightNormalized: 0.80, velocity: 1.1, acceleration: 2.5, pinchOpenness: 0.9)
        ]

        let snapshot = HandTrackingSnapshot(
            primaryHand: fourHands[3],
            secondaryHand: fourHands[0],
            hands: fourHands,
            handCount: 4,
            usedDepthFallback: false
        )

        let smilingExpr = ExpressionState(
            detected: true,
            source: .frontTrueDepth,
            smileAmount: 0.80,
            frownAmount: 0.0,
            mouthOpenAmount: 0.75,
            browRaiseAmount: 0.2,
            headTilt: 0.0,
            distanceMeters: 0.45,
            armSpread: 0,
            armHeight: 0.5,
            bodyEnergy: 0.5,
            moodLabel: "Joyful Chorus · Major"
        )

        let out = SoundscapeMappingBuilder.buildControlPacket(
            config: cfg,
            motion: MotionAnalysisSnapshot(),
            hands: snapshot,
            orchestraVoices: [],
            expression: smilingExpr,
            sessionElapsed: 0,
            impulseID: 7
        )

        XCTAssertTrue(out.chordName.contains("maj"), "TrueDepth smile during 4-hand performance should select Major harmony")
        XCTAssertTrue(out.packet.voice0.active && out.packet.voice1.active && out.packet.voice2.active && out.packet.voice3.active,
                      "All 4 auto-detected hands must drive 4 simultaneous synth channels")
        XCTAssertTrue(out.packet.voice4.active, "Companion chord bed voice4 should also blend beneath the 4 channels")
        XCTAssertEqual(out.packet.voice0.engine, .ambientPad)
        XCTAssertEqual(out.packet.voice1.engine, .choir)
        XCTAssertEqual(out.packet.voice2.engine, .wavetable)
        XCTAssertEqual(out.packet.voice3.engine, .granularSynth)
        XCTAssertLessThan(out.packet.voice0.pan, -0.35, "Left-most hand should pan left")
        XCTAssertGreaterThan(out.packet.voice3.pan, 0.35, "Right-most hand should pan right")

        let dsp = MultiVoiceSoundscapeDSP(sampleRate: 44100.0)
        dsp.updateControl(out.packet)
        let frameCount = 2048
        var left = [Float](repeating: 0, count: frameCount)
        var right = [Float](repeating: 0, count: frameCount)
        left.withUnsafeMutableBufferPointer { lPtr in
            right.withUnsafeMutableBufferPointer { rPtr in
                dsp.render(frameCount: frameCount, left: lPtr.baseAddress!, right: rPtr.baseAddress!)
            }
        }
        let peak = max(left.map { abs($0) }.max() ?? 0, right.map { abs($0) }.max() ?? 0)
        XCTAssertGreaterThan(peak, 0.02, "4-hand multi-channel mix must produce clear audio output")
        XCTAssertLessThanOrEqual(peak, 1.0, "4-hand multi-channel mix must stay bounded without clipping")
    }

    func testBodyPoseAngleCalculationAndStanceClassification() {
        // Wide Wings / T-pose: arms extended horizontally (~90 deg from body, straight elbows ~180 deg)
        let wingsSkeleton = BodySkeletonJoints(
            neck: SIMD2<Float>(0.50, 0.25),
            root: SIMD2<Float>(0.50, 0.65),
            leftShoulder: SIMD2<Float>(0.42, 0.30),
            leftElbow: SIMD2<Float>(0.25, 0.30),
            leftWrist: SIMD2<Float>(0.10, 0.30),
            leftHip: SIMD2<Float>(0.44, 0.65),
            rightShoulder: SIMD2<Float>(0.58, 0.30),
            rightElbow: SIMD2<Float>(0.75, 0.30),
            rightWrist: SIMD2<Float>(0.90, 0.30),
            rightHip: SIMD2<Float>(0.56, 0.65)
        )
        let wings = ExpressionTracker.computeBodyAngles(skeleton: wingsSkeleton)
        XCTAssertTrue(wings.valid)
        XCTAssertEqual(wings.leftArmToBodyDeg, 90.0, accuracy: 8.0)
        XCTAssertEqual(wings.rightArmToBodyDeg, 90.0, accuracy: 8.0)
        XCTAssertEqual(wings.leftElbowBendDeg, 180.0, accuracy: 5.0)
        XCTAssertEqual(wings.stance, .wideWings)

        // Skyward Lift: arms raised upward (~150-180 deg from downward torso)
        let skySkeleton = BodySkeletonJoints(
            leftShoulder: SIMD2<Float>(0.42, 0.45),
            leftElbow: SIMD2<Float>(0.36, 0.28),
            leftWrist: SIMD2<Float>(0.32, 0.14),
            leftHip: SIMD2<Float>(0.44, 0.78),
            rightShoulder: SIMD2<Float>(0.58, 0.45),
            rightElbow: SIMD2<Float>(0.64, 0.28),
            rightWrist: SIMD2<Float>(0.68, 0.14),
            rightHip: SIMD2<Float>(0.56, 0.78)
        )
        let sky = ExpressionTracker.computeBodyAngles(skeleton: skySkeleton)
        XCTAssertGreaterThan(sky.leftArmToBodyDeg, 140.0)
        XCTAssertEqual(sky.stance, .skyward)

        // Conductor bent elbows (~90 deg elbow bend)
        let conductorSkeleton = BodySkeletonJoints(
            leftShoulder: SIMD2<Float>(0.42, 0.40),
            leftElbow: SIMD2<Float>(0.28, 0.48),
            leftWrist: SIMD2<Float>(0.28, 0.30),
            leftHip: SIMD2<Float>(0.44, 0.75),
            rightShoulder: SIMD2<Float>(0.58, 0.40),
            rightElbow: SIMD2<Float>(0.72, 0.48),
            rightWrist: SIMD2<Float>(0.72, 0.30),
            rightHip: SIMD2<Float>(0.56, 0.75)
        )
        let conductor = ExpressionTracker.computeBodyAngles(skeleton: conductorSkeleton)
        XCTAssertLessThan(conductor.leftElbowBendDeg, 105.0)
        XCTAssertEqual(conductor.stance, .conductor)
    }

    func testDirectionalSwishSweepsStereoPanLeftToRightAndRightToLeft() {
        func measureSwishStart(direction: Float) -> (leftStart: Float, rightStart: Float, leftEnd: Float, rightEnd: Float) {
            let dsp = MultiVoiceSoundscapeDSP(sampleRate: 44100.0)
            var packet = DSPControlPacket()
            packet.bypassEffectsForRawMode = true
            packet.masterGain = 0.9
            packet.swishID = 42
            packet.swishDirection = direction
            packet.swishIntensity = 0.95
            packet.swishBaseFreqHz = 360.0
            dsp.updateControl(packet)

            // Total duration ~0.34s (~15,000 samples); measure early half vs late half RMS
            let total = 14000
            var left = [Float](repeating: 0, count: total)
            var right = [Float](repeating: 0, count: total)
            left.withUnsafeMutableBufferPointer { lPtr in
                right.withUnsafeMutableBufferPointer { rPtr in
                    dsp.render(frameCount: total, left: lPtr.baseAddress!, right: rPtr.baseAddress!)
                }
            }

            func rms(_ slice: ArraySlice<Float>) -> Float {
                let s = slice.reduce(Float(0)) { $0 + $1 * $1 }
                return sqrtf(s / Float(max(1, slice.count)))
            }
            return (
                rms(left[400..<4500]),
                rms(right[400..<4500]),
                rms(left[9000..<13500]),
                rms(right[9000..<13500])
            )
        }

        let lr = measureSwishStart(direction: 1.0)
        XCTAssertGreaterThan(lr.leftStart, lr.rightStart * 1.4, "Left->Right swish must start louder in Left ear")
        XCTAssertGreaterThan(lr.rightEnd, lr.leftEnd * 1.4, "Left->Right swish must finish louder in Right ear")

        let rl = measureSwishStart(direction: -1.0)
        XCTAssertGreaterThan(rl.rightStart, rl.leftStart * 1.4, "Right->Left swish must start louder in Right ear")
        XCTAssertGreaterThan(rl.leftEnd, rl.rightEnd * 1.4, "Right->Left swish must finish louder in Left ear")
    }

    func testArpeggiatorCyclesChordNotesWithSweepingFilter() {
        let arp = ArpeggiatorConfig(
            enabled: true,
            pattern: .shimmer,
            bpm: 120.0,
            engine: .analogSynth,
            volume: 0.7,
            filterSweepRateHz: 0.5,
            filterSweepDepth: 0.9,
            filterResonance: 0.65
        )
        let chord = HarmonicProgressionEngine.currentChord(
            at: 0,
            autoEvolve: false,
            mood: .brightMajor,
            baseRoot: 0,
            lockedScale: .major
        )

        var seenFreqs = Set<Int>()
        var minCut: Float = .greatestFiniteMagnitude
        var maxCut: Float = 0

        for step in 0..<16 {
            let t = Double(step) * 0.125 // 8th/16th steps across 2 seconds (full 0.5 Hz sweep)
            let eval = ArpeggiatorEngine.evaluate(
                at: t,
                config: arp,
                chord: chord,
                motionMod: 0.25,
                elbowSharpness: 0.3
            )
            seenFreqs.insert(Int(eval.frequencyHz.rounded()))
            minCut = min(minCut, eval.cutoffHz)
            maxCut = max(maxCut, eval.cutoffHz)
        }

        XCTAssertGreaterThanOrEqual(seenFreqs.count, 3, "Arpeggiator must step across multiple chord tones")
        XCTAssertGreaterThan(maxCut, minCut * 2.5, "Sweep filter cutoff must span a wide musical range")

        var cfg = SoundscapeMappingBuilder.ConfigSnapshot()
        cfg.mode = .motionSonification
        cfg.sonificationStyle = .musical
        cfg.arpeggiator = arp

        let out = SoundscapeMappingBuilder.buildControlPacket(
            config: cfg,
            motion: MotionAnalysisSnapshot(),
            hands: HandTrackingSnapshot(),
            orchestraVoices: [],
            sessionElapsed: 0.35,
            impulseID: 1
        )
        XCTAssertTrue(out.packet.voice7.active, "Voice 7 should host the sweeping-filter arpeggiator when enabled")
        XCTAssertGreaterThan(out.packet.voice7.resonance, 0.5)
    }
}
