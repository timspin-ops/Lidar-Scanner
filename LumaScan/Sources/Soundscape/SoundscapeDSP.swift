import Foundation
import os.lock

// MARK: - Real-Time Unfair Lock

final class UnfairLock {
    private let rawLock: UnsafeMutablePointer<os_unfair_lock_s>

    init() {
        rawLock = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
        rawLock.initialize(to: os_unfair_lock_s())
    }

    deinit {
        rawLock.deinitialize(count: 1)
        rawLock.deallocate()
    }

    @inline(__always)
    func lock() {
        os_unfair_lock_lock(rawLock)
    }

    @inline(__always)
    func unlock() {
        os_unfair_lock_unlock(rawLock)
    }

    @inline(__always)
    func tryLock() -> Bool {
        os_unfair_lock_trylock(rawLock)
    }
}

// MARK: - Lock-Free Style Value-Type Control Packets

struct VoiceControlTarget {
    var active: Bool = false
    var engine: SynthEngineType = .ambientPad
    var frequencyHz: Float = 220.0
    var gain: Float = 0.0
    var cutoffHz: Float = 2800.0
    var resonance: Float = 0.25
    var timbre: Float = 0.45
    var vibratoDepth: Float = 0.0
    var vibratoRateHz: Float = 5.2
    var pan: Float = 0.0
    var azimuth: Float = 0.0
    var distanceMeters: Float = 1.2
    var impulseID: UInt32 = 0
    var impulseStrength: Float = 0.0
    var spatialEnabled: Bool = true
    var pitchGlideRate: Float = 0.0005
    var releaseRate: Float = 0.00009
}

struct DSPControlPacket {
    static let maxVoices = 8

    var voice0 = VoiceControlTarget()
    var voice1 = VoiceControlTarget()
    var voice2 = VoiceControlTarget()
    var voice3 = VoiceControlTarget()
    var voice4 = VoiceControlTarget()
    var voice5 = VoiceControlTarget()
    var voice6 = VoiceControlTarget()
    var voice7 = VoiceControlTarget()

    var effects = AudioEffectsRack.musicalDefault
    var motionIntensity: Float = 0.0
    var motionDirectionX: Float = 0.0
    var bypassEffectsForRawMode: Bool = false
    var masterGain: Float = 0.85
    var isMuted: Bool = false

    // Directional stereo swish trigger (+1 = L->R, -1 = R->L)
    var swishID: UInt32 = 0
    var swishDirection: Float = 1.0
    var swishIntensity: Float = 0.0
    var swishBaseFreqHz: Float = 320.0

    subscript(index: Int) -> VoiceControlTarget {
        get {
            switch index {
            case 0: return voice0
            case 1: return voice1
            case 2: return voice2
            case 3: return voice3
            case 4: return voice4
            case 5: return voice5
            case 6: return voice6
            case 7: return voice7
            default: return VoiceControlTarget()
            }
        }
        set {
            switch index {
            case 0: voice0 = newValue
            case 1: voice1 = newValue
            case 2: voice2 = newValue
            case 3: voice3 = newValue
            case 4: voice4 = newValue
            case 5: voice5 = newValue
            case 6: voice6 = newValue
            case 7: voice7 = newValue
            default: break
            }
        }
    }
}

struct AudioTelemetrySnapshot {
    var waveform: [Float]
    var meterLeft: Float
    var meterRight: Float
}

// MARK: - Single Voice DSP (10 Synth Engines + Binaural Voice Spatializer)

private final class SynthVoiceDSP {
    private let sampleRate: Float
    private let invSampleRate: Float

    // Precomputed wavetable bank: 4 tables × 256 samples
    private static let tableCount = 4
    private static let tableSize = 256
    private let wavetables: [Float]

    // Karplus-Strong physical string buffer
    private let stringSize = 4096
    private var stringBuffer: [Float]
    private var stringWriteIdx = 0
    private var stringLPState: Float = 0
    private var lastImpulseID: UInt32 = 0

    // Granular ring source + 4 grain heads
    private let grainPoolSize = 4096
    private var grainPool: [Float]
    private var grainPoolWrite = 0
    private var grainPhase0: Float = 0
    private var grainPhase1: Float = 0.25
    private var grainPhase2: Float = 0.50
    private var grainPhase3: Float = 0.75
    private var grainRead0: Float = 0
    private var grainRead1: Float = 700
    private var grainRead2: Float = 1400
    private var grainRead3: Float = 2100

    // Oscillator phases
    private var phase0: Float = 0
    private var phase1: Float = 0.13
    private var phase2: Float = 0.27
    private var phase3: Float = 0.41
    private var modPhase: Float = 0
    private var vibratoPhase: Float = 0
    private var lfoPhase: Float = 0
    private var bellStrikeEnv: Float = 0

    // SVF filter states
    private var svfLow: Float = 0
    private var svfBand: Float = 0

    // 3 parallel bandpass resonators for Choir formants
    private var f0Low: Float = 0, f0Band: Float = 0
    private var f1Low: Float = 0, f1Band: Float = 0
    private var f2Low: Float = 0, f2Band: Float = 0

    // Noise generator & pink filter state
    private var rngState: UInt32 = 0x1234_5678
    private var pinkB0: Float = 0
    private var pinkB1: Float = 0
    private var pinkB2: Float = 0

    // Smoothed parameters (zipper-free audio)
    private var smoothFreq: Float = 220
    private var smoothGain: Float = 0
    private var smoothCutoff: Float = 2800
    private var smoothTimbre: Float = 0.45
    private var smoothPan: Float = 0

    // Binaural ITD delay buffers (128 samples max)
    private let itdMask = 127
    private var itdLeftBuf: [Float]
    private var itdRightBuf: [Float]
    private var itdWriteIdx = 0
    private var headShadowLP: Float = 0

    init(sampleRate: Float, seedOffset: UInt32) {
        self.sampleRate = sampleRate
        self.invSampleRate = 1.0 / max(8000, sampleRate)
        self.rngState = 0x9E37_79B9 &+ (seedOffset &* 747796405)

        var tables = [Float](repeating: 0, count: Self.tableCount * Self.tableSize)
        for i in 0..<Self.tableSize {
            let theta = 2.0 * Float.pi * Float(i) / Float(Self.tableSize)
            // Table 0: Pure fundamental + soft 2nd harmonic
            tables[0 * Self.tableSize + i] = 0.9 * sinf(theta) + 0.1 * sinf(2 * theta)
            // Table 1: Warm odd harmonics (clarinet/organ)
            var t1: Float = 0
            for h in stride(from: 1, through: 7, by: 2) {
                t1 += sinf(Float(h) * theta) / Float(h * h)
            }
            tables[1 * Self.tableSize + i] = t1 * 0.85
            // Table 2: Vocal formant shimmer
            tables[2 * Self.tableSize + i] = 0.55 * sinf(theta) + 0.35 * sinf(3 * theta) + 0.25 * sinf(5 * theta) + 0.14 * sinf(7 * theta)
            // Table 3: Crisp digital saw-bell
            var t3: Float = 0
            for h in 1...10 {
                t3 += sinf(Float(h) * theta) / Float(h)
            }
            tables[3 * Self.tableSize + i] = t3 * 0.55
        }
        self.wavetables = tables

        self.stringBuffer = [Float](repeating: 0, count: stringSize)
        self.grainPool = [Float](repeating: 0, count: grainPoolSize)
        self.itdLeftBuf = [Float](repeating: 0, count: 128)
        self.itdRightBuf = [Float](repeating: 0, count: 128)

        // Seed grain pool with gentle initial harmonics so granular reads smoothly from sample 0
        for i in 0..<grainPoolSize {
            let p = Float(i) * 0.045
            grainPool[i] = 0.4 * sinf(p) + 0.25 * sinf(p * 1.5)
        }
    }

    @inline(__always)
    private func nextWhiteNoise() -> Float {
        rngState = rngState &* 1664525 &+ 1013904223
        return (Float(rngState >> 8) / Float(1 << 24)) * 2.0 - 1.0
    }

    @inline(__always)
    private func polyBLEP(t: Float, dt: Float) -> Float {
        if t < dt {
            let x = t / dt
            return x + x - x * x - 1.0
        } else if t > 1.0 - dt {
            let x = (t - 1.0) / dt
            return x * x + x + x + 1.0
        }
        return 0.0
    }

    @inline(__always)
    private func sampleWavetable(table: Int, phase: Float) -> Float {
        let clampedTable = max(0, min(Self.tableCount - 1, table))
        let fIdx = phase * Float(Self.tableSize)
        let i0 = Int(fIdx) & (Self.tableSize - 1)
        let i1 = (i0 + 1) & (Self.tableSize - 1)
        let frac = fIdx - floorf(fIdx)
        let base = clampedTable * Self.tableSize
        let a = wavetables[base + i0]
        let b = wavetables[base + i1]
        return a + (b - a) * frac
    }

    @inline(__always)
    private func svfLowpass(_ input: Float, cutoffHz: Float, resonance: Float) -> Float {
        let clampedCut = max(55.0, min(sampleRate * 0.42, cutoffHz))
        let f = 2.0 * sinf(Float.pi * clampedCut * invSampleRate)
        let q = max(0.15, 1.0 - max(0, min(0.88, resonance)) * 0.85)
        svfLow += f * svfBand
        let high = input - svfLow - q * svfBand
        svfBand += f * high
        return svfLow
    }

    private func triggerStrike(strength: Float) {
        let amp = max(0.15, min(1.0, strength))
        bellStrikeEnv = max(bellStrikeEnv, amp)

        // Excite Karplus-Strong delay line with filtered noise burst
        let mask = stringSize - 1
        let exciteLen = min(220, stringSize)
        for i in 0..<exciteLen {
            let idx = (stringWriteIdx - i + stringSize) & mask
            let env = 1.0 - Float(i) / Float(exciteLen)
            stringBuffer[idx] = max(-1, min(1, stringBuffer[idx] * 0.35 + nextWhiteNoise() * amp * env * 0.7))
        }
    }

    func renderSample(target: VoiceControlTarget) -> (left: Float, right: Float) {
        let targetGain = target.active ? max(0, min(1.0, target.gain)) : 0.0

        // Fast skip if voice is completely silent
        if targetGain < 0.0002 && smoothGain < 0.0002 {
            smoothGain = 0
            return (0, 0)
        }

        if target.impulseID != lastImpulseID && target.impulseStrength > 0.05 {
            lastImpulseID = target.impulseID
            triggerStrike(strength: target.impulseStrength)
        }

        // Smooth parameters per sample (portamento glide & lush ambient release tail)
        let glide = max(0.0001, min(0.01, target.pitchGlideRate))
        let gainRate = targetGain >= smoothGain ? Float(0.00085) : max(0.00003, min(0.005, target.releaseRate))
        smoothFreq += (max(24.0, min(3800.0, target.frequencyHz)) - smoothFreq) * glide
        smoothGain += (targetGain - smoothGain) * gainRate
        smoothCutoff += (max(70.0, min(16000.0, target.cutoffHz)) - smoothCutoff) * 0.0012
        smoothTimbre += (max(0.0, min(1.0, target.timbre)) - smoothTimbre) * 0.0012
        smoothPan += (max(-1.0, min(1.0, target.pan)) - smoothPan) * 0.0012

        // Vibrato + slow LFO
        vibratoPhase += target.vibratoRateHz * invSampleRate
        if vibratoPhase >= 1.0 { vibratoPhase -= 1.0 }
        lfoPhase += 0.23 * invSampleRate
        if lfoPhase >= 1.0 { lfoPhase -= 1.0 }

        let vibSemi = sinf(vibratoPhase * 2.0 * Float.pi) * target.vibratoDepth * 0.65
        let freq = max(24.0, min(4000.0, smoothFreq * powf(2.0, vibSemi / 12.0)))
        let dt = freq * invSampleRate

        phase0 += dt
        if phase0 >= 1.0 { phase0 -= 1.0 }

        var raw: Float = 0

        switch target.engine {
        case .analogSynth:
            phase1 += dt * 1.0045
            if phase1 >= 1.0 { phase1 -= 1.0 }
            phase2 += dt * 0.5
            if phase2 >= 1.0 { phase2 -= 1.0 }

            let saw0 = (2.0 * phase0 - 1.0) - polyBLEP(t: phase0, dt: dt)
            let saw1 = (2.0 * phase1 - 1.0) - polyBLEP(t: phase1, dt: dt * 1.0045)
            let subSq: Float = phase2 < 0.5 ? 1.0 : -1.0
            let mix = 0.42 * saw0 + 0.42 * saw1 + 0.24 * subSq * (0.3 + smoothTimbre * 0.7)
            raw = svfLowpass(mix, cutoffHz: smoothCutoff, resonance: target.resonance)

        case .fmSynth:
            let ratio: Float = smoothTimbre > 0.6 ? 3.0 : 2.0
            modPhase += dt * ratio
            if modPhase >= 1.0 { modPhase -= 1.0 }
            let modIndex = 0.4 + smoothTimbre * 5.2
            let mod = sinf(modPhase * 2.0 * Float.pi)
            let carrier = sinf(phase0 * 2.0 * Float.pi + modIndex * mod)
            let harmonic = 0.28 * smoothTimbre * sinf(phase0 * 4.0 * Float.pi + mod * 1.8)
            raw = svfLowpass((carrier + harmonic) * 0.72, cutoffHz: max(1800, smoothCutoff * 1.5), resonance: 0.18)

        case .wavetable:
            let pos = smoothTimbre * Float(Self.tableCount - 1)
            let idxA = Int(pos)
            let idxB = min(Self.tableCount - 1, idxA + 1)
            let frac = pos - Float(idxA)
            let sA = sampleWavetable(table: idxA, phase: phase0)
            let sB = sampleWavetable(table: idxB, phase: phase0)
            phase1 += dt * 0.997
            if phase1 >= 1.0 { phase1 -= 1.0 }
            let detuned = sampleWavetable(table: idxB, phase: phase1)
            let mixed = (sA + (sB - sA) * frac) * 0.72 + detuned * 0.28
            raw = svfLowpass(mixed, cutoffHz: smoothCutoff * 1.35, resonance: target.resonance)

        case .granularSynth:
            // Feed warm harmonic + shimmer into ring pool continuously
            phase1 += dt * 1.498
            if phase1 >= 1.0 { phase1 -= 1.0 }
            let src = 0.55 * sinf(phase0 * 2.0 * Float.pi) + 0.3 * sinf(phase1 * 2.0 * Float.pi) + 0.15 * nextWhiteNoise() * smoothTimbre
            grainPool[grainPoolWrite] = src
            grainPoolWrite = (grainPoolWrite + 1) % grainPoolSize

            let grainMask = grainPoolSize - 1
            let grainStep: Float = (14.0 + smoothTimbre * 18.0) * invSampleRate
            @inline(__always)
            func advanceGrain(gPhase: inout Float, readPos: inout Float, rate: Float) -> Float {
                gPhase += grainStep
                if gPhase >= 1.0 {
                    gPhase -= 1.0
                    let jitter = max(0, min(Float(grainPoolSize - 256), (nextWhiteNoise() * 0.5 + 0.5) * Float(grainPoolSize - 256)))
                    readPos = Float((grainPoolWrite + grainPoolSize - Int(jitter)) & grainMask)
                }
                readPos += rate
                if readPos >= Float(grainPoolSize) || readPos < 0 {
                    readPos = Float(Int(max(0, readPos)) & grainMask)
                }
                let i0 = Int(readPos) & grainMask
                let i1 = (i0 + 1) & grainMask
                let frac = readPos - floorf(readPos)
                let sample = grainPool[i0] + (grainPool[i1] - grainPool[i0]) * frac
                let win = 0.5 - 0.5 * cosf(2.0 * Float.pi * gPhase)
                return sample * win
            }

            let g0 = advanceGrain(gPhase: &grainPhase0, readPos: &grainRead0, rate: 1.0)
            let g1 = advanceGrain(gPhase: &grainPhase1, readPos: &grainRead1, rate: 1.5)
            let g2 = advanceGrain(gPhase: &grainPhase2, readPos: &grainRead2, rate: 2.0)
            let g3 = advanceGrain(gPhase: &grainPhase3, readPos: &grainRead3, rate: 0.5)
            raw = svfLowpass((g0 + g1 + g2 + g3) * 0.45, cutoffHz: smoothCutoff * 1.4, resonance: 0.22)

        case .ambientPad:
            phase1 += dt * 1.006
            if phase1 >= 1.0 { phase1 -= 1.0 }
            phase2 += dt * 0.994
            if phase2 >= 1.0 { phase2 -= 1.0 }
            phase3 += dt * 1.498 // gentle fifth shimmer
            if phase3 >= 1.0 { phase3 -= 1.0 }

            let s0 = (2.0 * phase0 - 1.0) - polyBLEP(t: phase0, dt: dt)
            let s1 = (2.0 * phase1 - 1.0) - polyBLEP(t: phase1, dt: dt * 1.006)
            let s2 = (2.0 * phase2 - 1.0) - polyBLEP(t: phase2, dt: dt * 0.994)
            let s3 = sinf(phase3 * 2.0 * Float.pi)
            let driftCut = smoothCutoff * (0.72 + 0.35 * sinf(lfoPhase * 2.0 * Float.pi))
            raw = svfLowpass((s0 + s1 + s2) * 0.24 + s3 * (0.14 + smoothTimbre * 0.22), cutoffHz: driftCut, resonance: 0.25)

        case .choir:
            phase1 += dt * 1.0035
            if phase1 >= 1.0 { phase1 -= 1.0 }
            let sawA = (2.0 * phase0 - 1.0) - polyBLEP(t: phase0, dt: dt)
            let sawB = (2.0 * phase1 - 1.0) - polyBLEP(t: phase1, dt: dt * 1.0035)
            let glottal = (sawA + sawB) * 0.5

            // Morph vowels A -> I -> O -> U smoothly across timbre (0...1)
            let f1Freq: Float
            let f2Freq: Float
            let f3Freq: Float
            if smoothTimbre < 0.33 {
                let u = smoothTimbre / 0.33
                f1Freq = 730 + (270 - 730) * u
                f2Freq = 1090 + (2290 - 1090) * u
                f3Freq = 2440 + (3010 - 2440) * u
            } else if smoothTimbre < 0.66 {
                let u = (smoothTimbre - 0.33) / 0.33
                f1Freq = 270 + (570 - 270) * u
                f2Freq = 2290 + (840 - 2290) * u
                f3Freq = 3010 + (2410 - 3010) * u
            } else {
                let u = (smoothTimbre - 0.66) / 0.34
                f1Freq = 570 + (300 - 570) * u
                f2Freq = 840 + (870 - 840) * u
                f3Freq = 2410 + (2240 - 2410) * u
            }

            @inline(__always)
            func formantBP(_ input: Float, freq: Float, low: inout Float, band: inout Float) -> Float {
                let c = 2.0 * sinf(Float.pi * min(sampleRate * 0.4, freq) * invSampleRate)
                low += c * band
                let high = input - low - 0.14 * band
                band += c * high
                return band
            }

            let b0 = formantBP(glottal, freq: f1Freq, low: &f0Low, band: &f0Band)
            let b1 = formantBP(glottal, freq: f2Freq, low: &f1Low, band: &f1Band) * 0.72
            let b2 = formantBP(glottal, freq: f3Freq, low: &f2Low, band: &f2Band) * 0.45
            raw = (b0 + b1 + b2) * 0.55

        case .bell:
            phase1 += dt * 2.0
            if phase1 >= 1.0 { phase1 -= 1.0 }
            phase2 += dt * 2.756
            if phase2 >= 1.0 { phase2 -= 1.0 }
            phase3 += dt * 4.07
            if phase3 >= 1.0 { phase3 -= 1.0 }

            bellStrikeEnv *= 0.99962
            let strikeGain = 0.28 + bellStrikeEnv * 0.95
            let p0 = sinf(phase0 * 2.0 * Float.pi)
            let p1 = sinf(phase1 * 2.0 * Float.pi) * (0.45 + smoothTimbre * 0.25)
            let p2 = sinf(phase2 * 2.0 * Float.pi) * (0.28 + smoothTimbre * 0.32) * (0.35 + bellStrikeEnv * 0.65)
            let p3 = sinf(phase3 * 2.0 * Float.pi) * (0.14 + smoothTimbre * 0.25) * bellStrikeEnv
            raw = (p0 + p1 + p2 + p3) * 0.45 * strikeGain

        case .drone:
            phase1 += dt * 0.5
            if phase1 >= 1.0 { phase1 -= 1.0 }
            phase2 += dt * 1.498
            if phase2 >= 1.0 { phase2 -= 1.0 }
            phase3 += dt * 0.996
            if phase3 >= 1.0 { phase3 -= 1.0 }

            let root = sinf(phase0 * 2.0 * Float.pi)
            let sub = sinf(phase1 * 2.0 * Float.pi)
            let fifth = sinf(phase2 * 2.0 * Float.pi)
            let beat = sinf(phase3 * 2.0 * Float.pi)
            let folded = tanhf((root + beat * 0.65) * (1.0 + smoothTimbre * 1.8))
            raw = svfLowpass(sub * 0.45 + folded * 0.40 + fifth * 0.25, cutoffHz: smoothCutoff * 0.65, resonance: 0.15)

        case .physicalModeling:
            let stringMask = stringSize - 1
            let clampedFreq = max(48.0, min(1800.0, freq))
            let periodFloat = max(4.0, min(Float(stringSize - 4), sampleRate / clampedFreq))
            let delayInt = Int(periodFloat)
            let frac = periodFloat - Float(delayInt)

            let readA = (stringWriteIdx - delayInt + stringSize) & stringMask
            let readB = (readA - 1 + stringSize) & stringMask
            let delayed = stringBuffer[readA] * (1.0 - frac) + stringBuffer[readB] * frac

            // Loop lowpass damping controlled by timbre (higher = brighter nylon/steel string)
            let dampCoeff = 0.28 + smoothTimbre * 0.56
            stringLPState = stringLPState + dampCoeff * (delayed - stringLPState)
            // Continuous bow/air excitation scaled by smoothGain + noise micro-bowing
            let bowNoise = nextWhiteNoise() * (0.008 + smoothTimbre * 0.025) * max(0.2, smoothGain)
            let nextSample = max(-1.0, min(1.0, stringLPState * 0.994 + bowNoise))

            stringBuffer[stringWriteIdx] = nextSample
            stringWriteIdx = (stringWriteIdx + 1) & stringMask
            raw = svfLowpass(nextSample, cutoffHz: smoothCutoff * 1.4, resonance: 0.15)

        case .experimentalNoise:
            let white = nextWhiteNoise()
            pinkB0 = 0.99765 * pinkB0 + white * 0.0990460
            pinkB1 = 0.96300 * pinkB1 + white * 0.2965164
            pinkB2 = 0.57000 * pinkB2 + white * 1.0526913
            let pink = (pinkB0 + pinkB1 + pinkB2 + white * 0.1848) * 0.18

            let ringMod = sinf(phase0 * 2.0 * Float.pi)
            let mixed = pink * (1.0 - smoothTimbre * 0.35) + (pink * ringMod * 2.2) * (0.35 + smoothTimbre * 0.65)
            raw = svfLowpass(mixed, cutoffHz: smoothCutoff, resonance: min(0.84, 0.38 + smoothTimbre * 0.45))
        }

        let mono = raw * smoothGain

        // Stereo localization + optional binaural ITD / head-shadowing
        let pan = max(-1.0, min(1.0, target.spatialEnabled ? smoothPan : 0.0))
        let angle = (pan + 1.0) * 0.25 * Float.pi
        let leftGain = cosf(angle)
        let rightGain = sinf(angle)

        // Distance air attenuation
        let distAtten: Float = target.spatialEnabled
            ? (1.0 / (1.0 + max(0, target.distanceMeters - 0.4) * 0.22))
            : 1.0

        var outL = mono * leftGain * distAtten
        var outR = mono * rightGain * distAtten

        if target.spatialEnabled {
            // Interaural Time Difference (up to 0.62 ms ≈ 27 samples @ 44.1 kHz)
            itdLeftBuf[itdWriteIdx] = outL
            itdRightBuf[itdWriteIdx] = outR

            let maxITD = min(30.0, sampleRate * 0.00062)
            let itdSamples = Int(abs(pan) * maxITD)
            if pan >= 0 {
                // Sound on right -> delay left ear slightly & apply gentle head-shadow lowpass
                let readIdx = (itdWriteIdx - itdSamples + 128) & itdMask
                headShadowLP += 0.38 * (itdLeftBuf[readIdx] - headShadowLP)
                outL = headShadowLP
            } else {
                let readIdx = (itdWriteIdx - itdSamples + 128) & itdMask
                headShadowLP += 0.38 * (itdRightBuf[readIdx] - headShadowLP)
                outR = headShadowLP
            }
            itdWriteIdx = (itdWriteIdx + 1) & itdMask
        }

        return (outL, outR)
    }
}

// MARK: - Multi-Voice Master Engine & 10-Effect Rack

final class MultiVoiceSoundscapeDSP {
    let sampleRate: Float

    private let controlLock = UnfairLock()
    private var controlPacket = DSPControlPacket()

    private let telemetryLock = UnfairLock()
    private var telemetryWaveform = [Float](repeating: 0, count: 64)
    private var telemetryMeterL: Float = 0
    private var telemetryMeterR: Float = 0

    private let voices: [SynthVoiceDSP]

    // Effect buffers (all pre-allocated once in init)
    // 1. Chorus + Flanger modulated stereo delay line
    private let modBufSize = 4096
    private let modMask = 4095
    private var modBufL: [Float]
    private var modBufR: [Float]
    private var modWrite = 0
    private var chorusLfo: Float = 0
    private var flangerLfo: Float = 0
    private var flangerFbL: Float = 0
    private var flangerFbR: Float = 0

    // 2. Phaser (4 allpass stages L/R)
    private var phaserLfo: Float = 0
    private var apL0: Float = 0, apL1: Float = 0, apL2: Float = 0, apL3: Float = 0
    private var apR0: Float = 0, apR1: Float = 0, apR2: Float = 0, apR3: Float = 0
    private var phaserFbL: Float = 0
    private var phaserFbR: Float = 0

    // 3. Auto Pan LFO
    private var autoPanLfo: Float = 0

    // 4. Bitcrush hold states
    private var crushCounter: Int = 0
    private var crushHoldL: Float = 0
    private var crushHoldR: Float = 0

    // 5. Tape saturation gentle HF warmth LP
    private var tapeLpL: Float = 0
    private var tapeLpR: Float = 0

    // 6. Stereo Ping-Pong Delay
    private let delayBufSize: Int
    private var delayBufL: [Float]
    private var delayBufR: [Float]
    private var delayWrite = 0
    private var delayLpL: Float = 0
    private var delayLpR: Float = 0

    // 7. Stereo Schroeder/Freeverb Reverb (4 combs + 2 allpasses per channel)
    private var revCombL0: [Float], revCombL1: [Float], revCombL2: [Float], revCombL3: [Float]
    private var revCombR0: [Float], revCombR1: [Float], revCombR2: [Float], revCombR3: [Float]
    private var revIdxL = (0, 0, 0, 0)
    private var revIdxR = (0, 0, 0, 0)
    private var revCombLpL = (Float(0), Float(0), Float(0), Float(0))
    private var revCombLpR = (Float(0), Float(0), Float(0), Float(0))
    private var revApL0: [Float], revApL1: [Float]
    private var revApR0: [Float], revApR1: [Float]
    private var revApIdxL = (0, 0)
    private var revApIdxR = (0, 0)

    // DC Blocker states
    private var dcPrevInL: Float = 0, dcPrevOutL: Float = 0
    private var dcPrevInR: Float = 0, dcPrevOutR: Float = 0

    // Directional Stereo Swish synthesizer states (zero heap allocations)
    private var lastSwishID: UInt32 = 0
    private var swishRemaining: Int = 0
    private var swishDuration: Int = 15000
    private var swishDir: Float = 1.0
    private var swishAmp: Float = 0
    private var swishBaseHz: Float = 320
    private var swishRng: UInt32 = 0x51A7_9C3D
    private var swishPinkB0: Float = 0, swishPinkB1: Float = 0, swishPinkB2: Float = 0
    private var swishBpLow: Float = 0, swishBpBand: Float = 0
    private var swishPhase: Float = 0

    init(sampleRate: Double = 44100.0) {
        let sr = Float(max(22050.0, sampleRate))
        self.sampleRate = sr

        self.voices = (0..<DSPControlPacket.maxVoices).map { i in
            SynthVoiceDSP(sampleRate: sr, seedOffset: UInt32(i + 1))
        }

        self.modBufL = [Float](repeating: 0, count: modBufSize)
        self.modBufR = [Float](repeating: 0, count: modBufSize)

        self.delayBufSize = Int(sr * 1.5)
        self.delayBufL = [Float](repeating: 0, count: delayBufSize)
        self.delayBufR = [Float](repeating: 0, count: delayBufSize)

        let scale = sr / 44100.0
        self.revCombL0 = [Float](repeating: 0, count: max(64, Int(1557 * scale)))
        self.revCombL1 = [Float](repeating: 0, count: max(64, Int(1617 * scale)))
        self.revCombL2 = [Float](repeating: 0, count: max(64, Int(1491 * scale)))
        self.revCombL3 = [Float](repeating: 0, count: max(64, Int(1422 * scale)))

        self.revCombR0 = [Float](repeating: 0, count: max(64, Int(1580 * scale)))
        self.revCombR1 = [Float](repeating: 0, count: max(64, Int(1640 * scale)))
        self.revCombR2 = [Float](repeating: 0, count: max(64, Int(1514 * scale)))
        self.revCombR3 = [Float](repeating: 0, count: max(64, Int(1445 * scale)))

        self.revApL0 = [Float](repeating: 0, count: max(32, Int(556 * scale)))
        self.revApL1 = [Float](repeating: 0, count: max(32, Int(441 * scale)))
        self.revApR0 = [Float](repeating: 0, count: max(32, Int(579 * scale)))
        self.revApR1 = [Float](repeating: 0, count: max(32, Int(464 * scale)))
    }

    func updateControl(_ packet: DSPControlPacket) {
        controlLock.lock()
        controlPacket = packet
        controlLock.unlock()
    }

    func snapshotTelemetry() -> AudioTelemetrySnapshot {
        telemetryLock.lock()
        let copy = AudioTelemetrySnapshot(
            waveform: telemetryWaveform,
            meterLeft: telemetryMeterL,
            meterRight: telemetryMeterR
        )
        telemetryLock.unlock()
        return copy
    }

    @inline(__always)
    private func readLinear(_ buf: [Float], backSamples: Float) -> Float {
        let pos = Float(modWrite) - backSamples
        let wrapped = pos < 0 ? pos + Float(modBufSize) : pos
        let i0 = Int(wrapped) & modMask
        let i1 = (i0 + 1) & modMask
        let frac = wrapped - floorf(wrapped)
        return buf[i0] + (buf[i1] - buf[i0]) * frac
    }

    /// Renders `frameCount` stereo samples into `left` and `right` without any heap allocations.
    func render(
        frameCount: Int,
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>
    ) {
        var packet = DSPControlPacket()
        if controlLock.tryLock() {
            packet = controlPacket
            controlLock.unlock()
        } else {
            packet = controlPacket
        }

        if packet.isMuted || packet.masterGain <= 0.0001 {
            for i in 0..<frameCount {
                left[i] = 0
                right[i] = 0
            }
            if telemetryLock.tryLock() {
                for i in 0..<64 { telemetryWaveform[i] = 0 }
                telemetryMeterL = 0
                telemetryMeterR = 0
                telemetryLock.unlock()
            }
            return
        }

        let invSR = 1.0 / sampleRate
        let motion = max(0, min(1, packet.motionIntensity))
        let dirX = max(-1, min(1, packet.motionDirectionX))
        let applyFX = !packet.bypassEffectsForRawMode
        let fx = packet.effects
        let master = max(0, min(1.0, packet.masterGain))

        // Effect effective amounts (base + motion modulation)
        @inline(__always)
        func eff(_ slot: AudioEffectSlot) -> Float {
            guard slot.enabled else { return 0 }
            return min(1.0, slot.amount * (0.65 + motion * slot.motionMod * 0.75))
        }

        let tapeAmt = applyFX ? eff(fx.tapeSaturation) : 0
        let distAmt = applyFX ? eff(fx.distortion) : 0
        let crushAmt = applyFX ? eff(fx.bitcrush) : 0
        let phaserAmt = applyFX ? eff(fx.phaser) : 0
        let flangerAmt = applyFX ? eff(fx.flanger) : 0
        let chorusAmt = applyFX ? eff(fx.chorus) : 0
        let autoPanAmt = applyFX ? eff(fx.autoPan) : 0
        let delayAmt = applyFX ? eff(fx.delay) : 0
        let reverbAmt = applyFX ? eff(fx.reverb) : 0
        let spatialOn = applyFX && fx.spatialAudio.enabled

        if packet.swishID != lastSwishID && packet.swishIntensity > 0.08 {
            lastSwishID = packet.swishID
            swishDuration = max(4096, Int(sampleRate * 0.34))
            swishRemaining = swishDuration
            swishDir = packet.swishDirection >= 0 ? 1.0 : -1.0
            swishAmp = min(1.0, packet.swishIntensity) * 0.78
            swishBaseHz = max(160.0, min(900.0, packet.swishBaseFreqHz))
        }

        var v0 = packet.voice0; v0.spatialEnabled = spatialOn && v0.spatialEnabled
        var v1 = packet.voice1; v1.spatialEnabled = spatialOn && v1.spatialEnabled
        var v2 = packet.voice2; v2.spatialEnabled = spatialOn && v2.spatialEnabled
        var v3 = packet.voice3; v3.spatialEnabled = spatialOn && v3.spatialEnabled
        var v4 = packet.voice4; v4.spatialEnabled = spatialOn && v4.spatialEnabled
        var v5 = packet.voice5; v5.spatialEnabled = spatialOn && v5.spatialEnabled
        var v6 = packet.voice6; v6.spatialEnabled = spatialOn && v6.spatialEnabled
        var v7 = packet.voice7; v7.spatialEnabled = spatialOn && v7.spatialEnabled

        let delaySamples = max(64, min(delayBufSize - 2, Int(sampleRate * (0.31 - motion * 0.08))))
        var rmsL: Float = 0
        var rmsR: Float = 0
        let strideStep = max(1, frameCount / 64)

        for i in 0..<frameCount {
            var sumL: Float = 0
            var sumR: Float = 0

            if v0.active { let s = voices[0].renderSample(target: v0); sumL += s.left; sumR += s.right }
            if v1.active { let s = voices[1].renderSample(target: v1); sumL += s.left; sumR += s.right }
            if v2.active { let s = voices[2].renderSample(target: v2); sumL += s.left; sumR += s.right }
            if v3.active { let s = voices[3].renderSample(target: v3); sumL += s.left; sumR += s.right }
            if v4.active { let s = voices[4].renderSample(target: v4); sumL += s.left; sumR += s.right }
            if v5.active { let s = voices[5].renderSample(target: v5); sumL += s.left; sumR += s.right }
            if v6.active { let s = voices[6].renderSample(target: v6); sumL += s.left; sumR += s.right }
            if v7.active { let s = voices[7].renderSample(target: v7); sumL += s.left; sumR += s.right }

            var sL = sumL
            var sR = sumR

            if swishRemaining > 0 {
                let progress = 1.0 - Float(swishRemaining) / Float(max(1, swishDuration))
                swishRemaining -= 1

                swishRng = swishRng &* 1664525 &+ 1013904223
                let w = (Float(swishRng >> 8) / Float(1 << 24)) * 2.0 - 1.0
                swishPinkB0 = 0.99765 * swishPinkB0 + w * 0.0990460
                swishPinkB1 = 0.96300 * swishPinkB1 + w * 0.2965164
                swishPinkB2 = 0.57000 * swishPinkB2 + w * 1.0526913
                let pink = (swishPinkB0 + swishPinkB1 + swishPinkB2 + w * 0.1848) * 0.22

                // Bell-shaped Doppler crest bandpass + harmonic shimmer whistle
                let crest = sinf(Float.pi * progress)
                let centerFreq = min(sampleRate * 0.36, 360.0 + crest * 4200.0)
                let cf = 2.0 * sinf(Float.pi * centerFreq * invSR)
                swishBpLow += cf * swishBpBand
                let bpHigh = pink - swishBpLow - 0.32 * swishBpBand
                swishBpBand += cf * bpHigh

                swishPhase += (swishBaseHz * (0.85 + crest * 0.65)) * invSR
                if swishPhase >= 1.0 { swishPhase -= 1.0 }
                let whistle = sinf(swishPhase * 2.0 * Float.pi) * 0.22 * crest

                let swishMono = (swishBpBand * 1.45 + whistle) * crest * swishAmp
                let swishPan = max(-0.98, min(0.98, -swishDir * 0.95 + (swishDir * 1.90) * progress))
                let panAngle = (swishPan + 1.0) * 0.25 * Float.pi
                sL += swishMono * cosf(panAngle)
                sR += swishMono * sinf(panAngle)
            }

            if applyFX {
                // 1. Tape Saturation
                if tapeAmt > 0.001 {
                    let drive = 1.0 + tapeAmt * 2.4
                    let satL = tanhf((sL + 0.03 * sL * sL) * drive) / drive
                    let satR = tanhf((sR + 0.03 * sR * sR) * drive) / drive
                    tapeLpL += 0.42 * (satL - tapeLpL)
                    tapeLpR += 0.42 * (satR - tapeLpR)
                    sL = sL + (tapeLpL - sL) * tapeAmt
                    sR = sR + (tapeLpR - sR) * tapeAmt
                }

                // 2. Distortion
                if distAmt > 0.001 {
                    let drive = 1.0 + distAmt * 7.5
                    let dL = tanhf(sL * drive) * 0.72
                    let dR = tanhf(sR * drive) * 0.72
                    sL = sL + (dL - sL) * distAmt
                    sR = sR + (dR - sR) * distAmt
                }

                // 3. Bitcrush
                if crushAmt > 0.001 {
                    let holdFactor = 1 + Int(crushAmt * 14.0)
                    let levels = max(4.0, 64.0 - crushAmt * 56.0)
                    if crushCounter <= 0 {
                        crushCounter = holdFactor
                        crushHoldL = roundf(sL * levels) / levels
                        crushHoldR = roundf(sR * levels) / levels
                    } else {
                        crushCounter -= 1
                    }
                    sL = sL + (crushHoldL - sL) * crushAmt
                    sR = sR + (crushHoldR - sR) * crushAmt
                }

                // 4. Phaser (4-stage allpass)
                if phaserAmt > 0.001 {
                    phaserLfo += (0.35 + motion * 1.4) * invSR
                    if phaserLfo >= 1.0 { phaserLfo -= 1.0 }
                    let sweep = 0.5 + 0.5 * sinf(phaserLfo * 2.0 * Float.pi)
                    let fc = 280.0 + sweep * 2600.0
                    let a = (tanf(Float.pi * fc * invSR) - 1.0) / (tanf(Float.pi * fc * invSR) + 1.0)

                    @inline(__always)
                    func ap1(_ x: Float, z: inout Float, coeff: Float) -> Float {
                        let y = coeff * x + z
                        z = x - coeff * y
                        return y
                    }

                    var xL = sL + phaserFbL * 0.45
                    xL = ap1(xL, z: &apL0, coeff: a)
                    xL = ap1(xL, z: &apL1, coeff: a)
                    xL = ap1(xL, z: &apL2, coeff: a)
                    xL = ap1(xL, z: &apL3, coeff: a)
                    phaserFbL = xL

                    var xR = sR + phaserFbR * 0.45
                    xR = ap1(xR, z: &apR0, coeff: a)
                    xR = ap1(xR, z: &apR1, coeff: a)
                    xR = ap1(xR, z: &apR2, coeff: a)
                    xR = ap1(xR, z: &apR3, coeff: a)
                    phaserFbR = xR

                    sL = sL + xL * phaserAmt * 0.55
                    sR = sR + xR * phaserAmt * 0.55
                }

                // Write modulated delay buffer for Chorus & Flanger
                modBufL[modWrite] = sL + flangerFbL * 0.48
                modBufR[modWrite] = sR + flangerFbR * 0.48

                // 5. Flanger
                if flangerAmt > 0.001 {
                    flangerLfo += (0.28 + motion * 0.9) * invSR
                    if flangerLfo >= 1.0 { flangerLfo -= 1.0 }
                    let dL = sampleRate * (0.0008 + 0.0042 * (0.5 + 0.5 * sinf(flangerLfo * 2.0 * Float.pi)))
                    let dR = sampleRate * (0.0008 + 0.0042 * (0.5 + 0.5 * cosf(flangerLfo * 2.0 * Float.pi)))
                    let tapL = readLinear(modBufL, backSamples: dL)
                    let tapR = readLinear(modBufR, backSamples: dR)
                    flangerFbL = tapL * flangerAmt
                    flangerFbR = tapR * flangerAmt
                    sL += tapL * flangerAmt * 0.5
                    sR += tapR * flangerAmt * 0.5
                } else {
                    flangerFbL = 0
                    flangerFbR = 0
                }

                // 6. Chorus
                if chorusAmt > 0.001 {
                    chorusLfo += (0.75 + motion * 0.6) * invSR
                    if chorusLfo >= 1.0 { chorusLfo -= 1.0 }
                    let dL = sampleRate * (0.014 + 0.006 * sinf(chorusLfo * 2.0 * Float.pi))
                    let dR = sampleRate * (0.016 + 0.006 * sinf((chorusLfo + 0.35) * 2.0 * Float.pi))
                    let cL = readLinear(modBufL, backSamples: dL)
                    let cR = readLinear(modBufR, backSamples: dR)
                    sL = sL * (1.0 - chorusAmt * 0.25) + cL * chorusAmt * 0.6
                    sR = sR * (1.0 - chorusAmt * 0.25) + cR * chorusAmt * 0.6
                }

                modWrite = (modWrite + 1) & modMask

                // 7. Auto Pan
                if autoPanAmt > 0.001 {
                    autoPanLfo += (0.45 + motion * 1.6) * invSR
                    if autoPanLfo >= 1.0 { autoPanLfo -= 1.0 }
                    let lfoPan = sinf(autoPanLfo * 2.0 * Float.pi) * 0.7 + dirX * 0.3
                    let modPan = lfoPan * autoPanAmt
                    let gL = cosf((modPan + 1.0) * 0.25 * Float.pi) * 1.414
                    let gR = sinf((modPan + 1.0) * 0.25 * Float.pi) * 1.414
                    sL *= gL
                    sR *= gR
                }

                // 8. Ping-Pong Delay
                if delayAmt > 0.001 {
                    let readIdx = (delayWrite - delaySamples + delayBufSize) % delayBufSize
                    let dTapL = delayBufL[readIdx]
                    let dTapR = delayBufR[readIdx]
                    delayLpL += 0.32 * (dTapL - delayLpL)
                    delayLpR += 0.32 * (dTapR - delayLpR)
                    let fb: Float = 0.42 * min(1.0, 0.55 + delayAmt * 0.45)
                    delayBufL[delayWrite] = sL * 0.65 + delayLpR * fb
                    delayBufR[delayWrite] = sR * 0.65 + delayLpL * fb
                    sL += delayLpL * delayAmt * 0.55
                    sR += delayLpR * delayAmt * 0.55
                } else {
                    delayBufL[delayWrite] *= 0.9
                    delayBufR[delayWrite] *= 0.9
                }
                delayWrite = (delayWrite + 1) % delayBufSize

                // 9. Stereo Schroeder/Freeverb Hall Reverb
                if reverbAmt > 0.001 {
                    let wetInL = sL * 0.32
                    let wetInR = sR * 0.32
                    let damp: Float = 0.24
                    let roomFB: Float = 0.78 + reverbAmt * 0.11

                    @inline(__always)
                    func comb(_ x: Float, buf: inout [Float], idx: inout Int, lp: inout Float) -> Float {
                        let out = buf[idx]
                        lp = out * (1.0 - damp) + lp * damp
                        buf[idx] = x + lp * roomFB
                        idx = (idx + 1) % buf.count
                        return out
                    }

                    @inline(__always)
                    func revAP(_ x: Float, buf: inout [Float], idx: inout Int) -> Float {
                        let bufOut = buf[idx]
                        let out = -x + bufOut
                        buf[idx] = x + bufOut * 0.5
                        idx = (idx + 1) % buf.count
                        return out
                    }

                    var revL = comb(wetInL, buf: &revCombL0, idx: &revIdxL.0, lp: &revCombLpL.0)
                        + comb(wetInL, buf: &revCombL1, idx: &revIdxL.1, lp: &revCombLpL.1)
                        + comb(wetInL, buf: &revCombL2, idx: &revIdxL.2, lp: &revCombLpL.2)
                        + comb(wetInL, buf: &revCombL3, idx: &revIdxL.3, lp: &revCombLpL.3)
                    revL = revAP(revL * 0.25, buf: &revApL0, idx: &revApIdxL.0)
                    revL = revAP(revL, buf: &revApL1, idx: &revApIdxL.1)

                    var revR = comb(wetInR, buf: &revCombR0, idx: &revIdxR.0, lp: &revCombLpR.0)
                        + comb(wetInR, buf: &revCombR1, idx: &revIdxR.1, lp: &revCombLpR.1)
                        + comb(wetInR, buf: &revCombR2, idx: &revIdxR.2, lp: &revCombLpR.2)
                        + comb(wetInR, buf: &revCombR3, idx: &revIdxR.3, lp: &revCombLpR.3)
                    revR = revAP(revR * 0.25, buf: &revApR0, idx: &revApIdxR.0)
                    revR = revAP(revR, buf: &revApR1, idx: &revApIdxR.1)

                    sL += revL * reverbAmt * 0.72
                    sR += revR * reverbAmt * 0.72
                }
            }

            // DC blocker (20 Hz high-pass)
            let dcOutL = sL - dcPrevInL + 0.996 * dcPrevOutL
            dcPrevInL = sL
            dcPrevOutL = dcOutL

            let dcOutR = sR - dcPrevInR + 0.996 * dcPrevOutR
            dcPrevInR = sR
            dcPrevOutR = dcOutR

            // Soft limiter + NaN/Inf guard
            let finL = dcOutL.isFinite ? tanhf(dcOutL * master * 0.88) : 0
            let finR = dcOutR.isFinite ? tanhf(dcOutR * master * 0.88) : 0

            left[i] = finL
            right[i] = finR

            rmsL += finL * finL
            rmsR += finR * finR
        }

        if telemetryLock.tryLock() {
            let count = min(64, max(1, frameCount / strideStep))
            for idx in 0..<64 {
                let sampleIdx = min(frameCount - 1, idx * strideStep)
                telemetryWaveform[idx] = idx < count ? 0.5 * (left[sampleIdx] + right[sampleIdx]) : 0
            }
            let invN = 1.0 / Float(max(1, frameCount))
            telemetryMeterL = min(1.0, sqrtf(rmsL * invN) * 2.2)
            telemetryMeterR = min(1.0, sqrtf(rmsR * invN) * 2.2)
            telemetryLock.unlock()
        }
    }
}
