import ARKit
import AVFoundation
import Combine
import CoreMotion
import Foundation
import UIKit
import Vision
import simd

// MARK: - Testable Mapping Builder (All 5 Modes + Raw Reality vs Musical)

enum SoundscapeMappingBuilder {
    struct ConfigSnapshot: Sendable {
        var mode: SoundscapeMode = .motionSonification
        var sonificationStyle: SonificationStyle = .musical
        var selectedEngine: SynthEngineType = .ambientPad
        var scale: MusicalScale = .pentatonic
        var rootSemitone: Int = 0
        var customPitchClasses: Set<Int> = [0, 2, 4, 7, 9]
        var pitchQuantizeAmount: Float = 0.85
        var layers: [SoundscapeLayerConfig] = SoundscapeLayerConfig.defaultLayers
        var effects: AudioEffectsRack = .musicalDefault
        var isMuted: Bool = false
    }

    static func buildControlPacket(
        config: ConfigSnapshot,
        motion: MotionAnalysisSnapshot,
        hands: HandTrackingSnapshot,
        orchestraVoices: [OrchestraVoiceTelemetry],
        touchPrimary: TrackedHandState?,
        touchSecondary: TrackedHandState?,
        impulseID: UInt32
    ) -> (packet: DSPControlPacket, activeFrequencyHz: Float, activeNoteLabel: String) {
        var packet = DSPControlPacket()
        packet.effects = config.effects
        packet.isMuted = config.isMuted
        packet.motionIntensity = motion.motionMagnitude
        packet.motionDirectionX = motion.motionDirection.x
        packet.masterGain = 0.85

        var headlineFreq: Float = 0

        switch config.mode {
        case .motionSonification:
            let isRaw = (config.sonificationStyle == .rawReality)
            packet.bypassEffectsForRawMode = isRaw

            // Distance (closer = higher pitch) mapped exponentially across 0.25...3.8 m
            let proxNorm = max(0, min(1, 1.0 - (motion.proximityMeters - 0.25) / 3.55))
            let rawHz = MusicalPitchMapper.exponentialFrequency(normalized: proxNorm, minHz: 73.42, octaves: 3.5)

            let mainFreq: Float
            if isRaw {
                mainFreq = rawHz
            } else {
                mainFreq = MusicalPitchMapper.mapFrequency(
                    rawHz,
                    scale: config.scale,
                    rootSemitone: config.rootSemitone,
                    customPitchClasses: config.customPitchClasses,
                    quantizeAmount: config.pitchQuantizeAmount
                )
            }

            // Motion speed -> volume
            let speedGain = isRaw
                ? min(0.92, motion.rawMagnitude * 1.45 + motion.motionSpeed * 0.28)
                : min(0.88, max(motion.motionMagnitude * 0.85, motion.motionSpeed * 0.35))

            let cutoff = isRaw
                ? (300.0 + motion.motionSmoothness * 7500.0)
                : (360.0 + motion.motionSmoothness * 5400.0 + motion.motionMagnitude * 2200.0)

            var v0 = VoiceControlTarget()
            v0.active = speedGain > 0.015
            v0.engine = config.selectedEngine
            v0.frequencyHz = mainFreq
            v0.gain = speedGain
            v0.cutoffHz = cutoff
            v0.resonance = isRaw ? 0.12 : 0.28
            v0.timbre = max(0.08, min(0.95, motion.harmonicComplexity))
            v0.vibratoDepth = isRaw ? 0 : min(1.0, motion.motionSpeed * 0.25)
            v0.pan = max(-0.92, min(0.92, motion.motionDirection.x))
            v0.distanceMeters = motion.proximityMeters
            v0.impulseID = impulseID
            v0.impulseStrength = min(1.0, motion.motionMagnitude * 1.3)
            packet[0] = v0
            headlineFreq = mainFreq

            // Periodic FFT movement harmonic voice
            if motion.periodicityConfidence > 0.35 && motion.dominantMotionHz > 0.2 {
                let fftNote = MusicalPitchMapper.frequencyFromPeriodicRate(
                    motion.dominantMotionHz,
                    scale: config.scale,
                    rootSemitone: config.rootSemitone,
                    customPitchClasses: config.customPitchClasses,
                    musical: !isRaw
                )
                var v1 = VoiceControlTarget()
                v1.active = speedGain > 0.03
                v1.engine = isRaw ? .wavetable : .bell
                v1.frequencyHz = fftNote
                v1.gain = min(0.45, speedGain * motion.periodicityConfidence * 0.65)
                v1.cutoffHz = 4200
                v1.timbre = 0.55
                v1.pan = -v0.pan * 0.5
                v1.distanceMeters = motion.proximityMeters
                v1.impulseID = impulseID
                v1.impulseStrength = motion.periodicityConfidence
                packet[1] = v1
            }

            // Musical shimmer harmony fifth
            if !isRaw && speedGain > 0.08 {
                var v2 = VoiceControlTarget()
                v2.active = true
                v2.engine = .ambientPad
                v2.frequencyHz = mainFreq * 1.4983
                v2.gain = speedGain * 0.34
                v2.cutoffHz = 2400
                v2.timbre = 0.38
                v2.pan = v0.pan * 0.4
                v2.distanceMeters = motion.proximityMeters
                packet[2] = v2
            }

        case .multiLayer:
            packet.bypassEffectsForRawMode = false
            for (slotIdx, layer) in config.layers.prefix(DSPControlPacket.maxVoices).enumerated() {
                guard layer.enabled else { continue }
                let metrics = motion.zones[layer.zone] ?? ZoneMotionMetrics()
                let proxNorm = max(0, min(1, 1.0 - (metrics.proximityMeters - 0.25) / 3.4))
                let octaveMul = powf(2.0, Float(layer.octaveOffset))
                let baseHz = MusicalPitchMapper.exponentialFrequency(normalized: proxNorm, minHz: 98.0, octaves: 2.5) * octaveMul
                let tunedHz = MusicalPitchMapper.mapFrequency(
                    baseHz,
                    scale: config.scale,
                    rootSemitone: config.rootSemitone,
                    customPitchClasses: config.customPitchClasses,
                    quantizeAmount: max(0.7, config.pitchQuantizeAmount)
                )

                let layerGain = min(0.75, (0.04 + metrics.energy * 0.85) * layer.volume)
                var v = VoiceControlTarget()
                v.active = layerGain > 0.015
                v.engine = layer.engine
                v.frequencyHz = tunedHz
                v.gain = layerGain
                v.cutoffHz = 420.0 + metrics.velocity * 2600.0 + motion.motionSmoothness * 1400.0
                v.resonance = 0.25
                v.timbre = max(0.15, min(0.95, 0.28 + metrics.energy * 0.65))
                v.pan = layer.zone.defaultPan
                v.distanceMeters = metrics.proximityMeters
                v.impulseID = impulseID
                v.impulseStrength = metrics.energy
                packet[slotIdx] = v

                if headlineFreq == 0 || metrics.energy > 0.2 {
                    headlineFreq = tunedHz
                }
            }

        case .theremin:
            packet.bypassEffectsForRawMode = false
            let activeHand = (touchPrimary?.detected == true) ? touchPrimary! : hands.primaryHand

            if activeHand.detected {
                let distNorm = max(0, min(1, 1.0 - (activeHand.distanceMeters - 0.14) / 1.21))
                let rawHz = MusicalPitchMapper.exponentialFrequency(normalized: distNorm, minHz: 110.0, octaves: 3.2)
                let tunedHz = MusicalPitchMapper.mapFrequency(
                    rawHz,
                    scale: config.scale,
                    rootSemitone: config.rootSemitone,
                    customPitchClasses: config.customPitchClasses,
                    quantizeAmount: config.pitchQuantizeAmount
                )

                let vol = max(0.06, min(0.92, activeHand.heightNormalized * 0.92))
                let vib = min(1.35, activeHand.velocity * 0.45)
                let fxDrive = min(1.0, activeHand.acceleration * 0.12)
                packet.motionIntensity = max(packet.motionIntensity, fxDrive)

                var v0 = VoiceControlTarget()
                v0.active = true
                v0.engine = config.selectedEngine
                v0.frequencyHz = tunedHz
                v0.gain = vol
                v0.cutoffHz = 800.0 + activeHand.heightNormalized * 4800.0 + activeHand.pinchOpenness * 1800.0
                v0.resonance = 0.22
                v0.timbre = max(0.15, min(0.95, activeHand.pinchOpenness))
                v0.vibratoDepth = vib
                v0.vibratoRateHz = 5.4
                v0.pan = (activeHand.screenPosition.x - 0.5) * 1.4
                v0.distanceMeters = activeHand.distanceMeters
                v0.impulseID = impulseID
                v0.impulseStrength = vol
                packet[0] = v0
                headlineFreq = tunedHz
            }

        case .dualHandTheremin:
            packet.bypassEffectsForRawMode = false
            let handA = (touchPrimary?.detected == true) ? touchPrimary! : hands.primaryHand
            let handB = (touchSecondary?.detected == true) ? touchSecondary! : hands.secondaryHand

            if handA.detected {
                let distNorm = max(0, min(1, 1.0 - (handA.distanceMeters - 0.14) / 1.21))
                let rawHz = MusicalPitchMapper.exponentialFrequency(normalized: distNorm, minHz: 110.0, octaves: 3.4)
                let tunedHz = MusicalPitchMapper.mapFrequency(
                    rawHz,
                    scale: config.scale,
                    rootSemitone: config.rootSemitone,
                    customPitchClasses: config.customPitchClasses,
                    quantizeAmount: config.pitchQuantizeAmount
                )

                let vol = handB.detected
                    ? max(0.04, min(0.95, handB.heightNormalized * 0.95))
                    : max(0.06, min(0.88, handA.heightNormalized * 0.88))

                let timbreB = handB.detected
                    ? max(0.08, min(0.98, 1.0 - (handB.distanceMeters - 0.14) / 1.1))
                    : handA.pinchOpenness

                let fxDrive = handB.detected
                    ? min(1.0, (handA.acceleration + handB.acceleration) * 0.08)
                    : min(1.0, handA.acceleration * 0.12)
                packet.motionIntensity = max(packet.motionIntensity, fxDrive)

                var v0 = VoiceControlTarget()
                v0.active = true
                v0.engine = config.selectedEngine
                v0.frequencyHz = tunedHz
                v0.gain = vol
                v0.cutoffHz = 550.0 + timbreB * 6400.0
                v0.resonance = 0.25
                v0.timbre = timbreB
                v0.vibratoDepth = min(1.4, handA.velocity * 0.5)
                v0.vibratoRateHz = 5.6
                v0.pan = (handA.screenPosition.x - 0.5) * 1.3
                v0.distanceMeters = handA.distanceMeters
                v0.impulseID = impulseID
                v0.impulseStrength = vol
                packet[0] = v0

                if handB.detected && timbreB > 0.35 {
                    var v1 = VoiceControlTarget()
                    v1.active = true
                    v1.engine = .choir
                    v1.frequencyHz = tunedHz * 0.5
                    v1.gain = vol * (timbreB - 0.35) * 0.65
                    v1.cutoffHz = 1800 + timbreB * 2200
                    v1.timbre = handB.pinchOpenness
                    v1.pan = (handB.screenPosition.x - 0.5) * 1.3
                    v1.distanceMeters = handB.distanceMeters
                    packet[1] = v1
                }

                headlineFreq = tunedHz
            }

        case .environmentalOrchestra:
            packet.bypassEffectsForRawMode = false
            for (idx, voice) in orchestraVoices.prefix(DSPControlPacket.maxVoices).enumerated() {
                let tunedHz = MusicalPitchMapper.mapFrequency(
                    voice.frequencyHz,
                    scale: config.scale,
                    rootSemitone: config.rootSemitone,
                    customPitchClasses: config.customPitchClasses,
                    quantizeAmount: max(0.85, config.pitchQuantizeAmount)
                )

                var v = VoiceControlTarget()
                v.active = voice.energy > 0.02
                v.engine = voice.role.defaultEngine
                v.frequencyHz = tunedHz
                v.gain = min(0.68, voice.energy * 0.65)
                v.cutoffHz = 550.0 + voice.energy * 4200.0
                v.resonance = 0.22
                v.timbre = max(0.18, min(0.92, voice.energy * 0.9))
                v.pan = max(-0.95, min(0.95, voice.azimuth))
                v.azimuth = voice.azimuth
                v.distanceMeters = voice.distanceMeters
                v.impulseID = impulseID
                v.impulseStrength = voice.energy
                packet[idx] = v

                if idx == 0 || voice.energy > 0.35 {
                    headlineFreq = tunedHz
                }
            }
        }

        let note = headlineFreq > 16 ? MusicalPitchMapper.noteName(for: headlineFreq) : "—"
        return (packet, headlineFreq, note)
    }
}

// MARK: - Non-Isolated Pipeline Bridge (Thread-Safe Real-Time ARKit -> DSP)

private final class SoundscapePipelineBridge: @unchecked Sendable {
    let lock = NSLock()
    let dsp: MultiVoiceSoundscapeDSP
    let motionAnalyzer = LiDARMotionAnalyzer()
    let handTracker = HandThereminTracker()
    let personQueue = DispatchQueue(label: "com.timspinops.lumascan.personcheck", qos: .utility)

    var configSnapshot = SoundscapeMappingBuilder.ConfigSnapshot()
    var sharedTinyBoost: Float = 1.8
    var lastCameraPosition: SIMD3<Float>?
    var latestMotion = MotionAnalysisSnapshot()
    var latestOrchestra: [OrchestraVoiceTelemetry] = []
    var latestAnchors: [UUID: LiDARMotionAnalyzer.RawOrchestraAnchor] = [:]
    var latestHeadlineFreq: Float = 0
    var latestHeadlineNote: String = "—"
    var impulseCounter: UInt32 = 1
    var lastImpulseAt: TimeInterval = 0
    var lastOrchestraUpdate: TimeInterval = 0
    var lastPersonCheckAt: TimeInterval = 0
    var detectedPersonAnchor: LiDARMotionAnalyzer.RawOrchestraAnchor?
    var isCheckingPerson = false
    var touchPrimary: TrackedHandState?
    var touchSecondary: TrackedHandState?

    init(sampleRate: Double = 44100.0) {
        self.dsp = MultiVoiceSoundscapeDSP(sampleRate: sampleRate)
    }
}

// MARK: - Spatial Soundscape Engine Coordinator

@MainActor
final class SpatialSoundscapeEngine: NSObject, ObservableObject, ARSessionDelegate {
    // Instrument Controls
    @Published var mode: SoundscapeMode = .motionSonification { didSet { syncConfigSnapshot() } }
    @Published var sonificationStyle: SonificationStyle = .musical { didSet { syncConfigSnapshot() } }
    @Published var selectedEngine: SynthEngineType = .ambientPad { didSet { syncConfigSnapshot() } }
    @Published var scale: MusicalScale = .pentatonic { didSet { syncConfigSnapshot() } }
    @Published var rootSemitone: Int = 0 { didSet { syncConfigSnapshot() } }
    @Published var customPitchClasses: Set<Int> = [0, 2, 4, 7, 9] { didSet { syncConfigSnapshot() } }
    @Published var pitchQuantizeAmount: Float = 0.85 { didSet { syncConfigSnapshot() } }
    @Published var tinyMovementBoost: Float = 1.8 { didSet { syncTinyBoost() } }
    @Published var layers: [SoundscapeLayerConfig] = SoundscapeLayerConfig.defaultLayers { didSet { syncConfigSnapshot() } }
    @Published var effects: AudioEffectsRack = .musicalDefault { didSet { syncConfigSnapshot() } }

    // Session & UX Toggles
    @Published var isMuted: Bool = false { didSet { syncConfigSnapshot() } }
    @Published var isAudioRunning: Bool = false
    @Published var showCameraFeed: Bool = true
    @Published var autoFlipThereminEnabled: Bool = true
    @Published var isUpsideDownThereminActive: Bool = false
    @Published var statusBanner: String = "Wave hands or sweep LiDAR through your room"

    // Live UI Telemetry (updated at 30 Hz from real-time pipeline)
    @Published var motionSnapshot = MotionAnalysisSnapshot()
    @Published var handSnapshot = HandTrackingSnapshot()
    @Published var orchestraVoices: [OrchestraVoiceTelemetry] = []
    @Published var activeFrequencyHz: Float = 0
    @Published var activeNoteLabel: String = "—"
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

    let arSession = ARSession()
    nonisolated private let bridge = SoundscapePipelineBridge(sampleRate: 44100.0)

    private var audioEngine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private let motionManager = CMMotionManager()

    // CoreMotion flip hysteresis
    private var previousModeBeforeFlip: SoundscapeMode?
    private var upsideDownSince: TimeInterval?
    private var uprightSince: TimeInterval?
    private var uiRefreshTimer: Timer?

    override init() {
        super.init()
        arSession.delegate = self
        syncConfigSnapshot()
    }

    func start() {
        UIApplication.shared.isIdleTimerDisabled = true
        bridge.motionAnalyzer.reset()
        bridge.handTracker.reset()
        startAudioEngine()
        startARSession()
        startCoreMotion()
        startUITimer()
    }

    func stop() {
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

    /// Enables interactive 1-finger or 2-finger touch control (works in Simulator and tactile on-device play).
    func updateTouches(primary: CGPoint?, secondary: CGPoint?, canvasSize: CGSize) {
        let w = max(1, Float(canvasSize.width))
        let h = max(1, Float(canvasSize.height))

        let pHand: TrackedHandState?
        if let p = primary {
            let nx = max(0, min(1, Float(p.x) / w))
            let ny = max(0, min(1, Float(p.y) / h))
            let dist = 0.16 + (1.0 - nx) * 0.95
            pHand = TrackedHandState(
                detected: true,
                screenPosition: SIMD2<Float>(nx, ny),
                distanceMeters: dist,
                heightNormalized: max(0, min(1, 1.0 - ny)),
                velocity: 0.45,
                acceleration: 1.2,
                pinchOpenness: 0.65
            )
        } else {
            pHand = nil
        }

        let sHand: TrackedHandState?
        if let s = secondary {
            let nx = max(0, min(1, Float(s.x) / w))
            let ny = max(0, min(1, Float(s.y) / h))
            sHand = TrackedHandState(
                detected: true,
                screenPosition: SIMD2<Float>(nx, ny),
                distanceMeters: 0.18 + (1.0 - nx) * 0.90,
                heightNormalized: max(0, min(1, 1.0 - ny)),
                velocity: 0.35,
                acceleration: 0.8,
                pinchOpenness: max(0, min(1, 1.0 - ny))
            )
        } else {
            sHand = nil
        }

        bridge.lock.lock()
        bridge.touchPrimary = pHand
        bridge.touchSecondary = sHand
        bridge.lock.unlock()

        if !isLiDARSupported || pHand != nil {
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
            layers: layers,
            effects: effects,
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
        bridge.lock.unlock()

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
                let isHit = (z == targetZone) || (z == .near && tp.distanceMeters < 0.65) || (z == .far && tp.distanceMeters >= 0.65)
                motion.zones[z] = ZoneMotionMetrics(
                    energy: isHit ? 0.72 : 0.08,
                    proximityMeters: tp.distanceMeters,
                    velocity: isHit ? 1.1 : 0.1,
                    centroid: tp.screenPosition
                )
            }
        }

        let syntheticOrchestra: [OrchestraVoiceTelemetry] = [
            OrchestraVoiceTelemetry(id: "sim-wall", role: .wall, label: "Wall · Ambient Pad", screenPosition: SIMD2<Float>(0.20, 0.42), azimuth: -0.6, distanceMeters: 2.1, energy: 0.42, frequencyHz: OrchestraRole.wall.baseFrequencyHz),
            OrchestraVoiceTelemetry(id: "sim-desk", role: .desk, label: "Desk · Bell Tones", screenPosition: SIMD2<Float>(0.50, 0.64), azimuth: 0.0, distanceMeters: 1.1, energy: tp != nil ? 0.68 : 0.28, frequencyHz: OrchestraRole.desk.baseFrequencyHz),
            OrchestraVoiceTelemetry(id: "sim-chair", role: .chair, label: "Chair · Warm Bass", screenPosition: SIMD2<Float>(0.78, 0.55), azimuth: 0.55, distanceMeters: 1.6, energy: 0.36, frequencyHz: OrchestraRole.chair.baseFrequencyHz)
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
            touchPrimary: tp,
            touchSecondary: ts,
            impulseID: imp
        )
        bridge.dsp.updateControl(mapped.packet)
        activeFrequencyHz = mapped.activeFrequencyHz
        activeNoteLabel = mapped.activeNoteLabel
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

    // MARK: - ARKit Setup

    private func startARSession() {
        #if !targetEnvironment(simulator)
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
        #else
        statusBanner = "Simulator Pad Active — drag fingers on canvas to perform"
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

            guard self.autoFlipThereminEnabled else {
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
                            self.statusBanner = "Upside-Down Theremin Active — wave hand in front of LiDAR"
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
                self.bridge.lock.unlock()

                let audioTel = self.bridge.dsp.snapshotTelemetry()
                self.motionSnapshot = m
                self.handSnapshot = self.bridge.handTracker.currentSnapshot()
                self.orchestraVoices = orch
                self.activeFrequencyHz = freq
                self.activeNoteLabel = note
                self.waveformSamples = audioTel.waveform
                self.meterLeft = audioTel.meterLeft
                self.meterRight = audioTel.meterRight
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
        var additions: [UUID: LiDARMotionAnalyzer.RawOrchestraAnchor] = [:]
        for anchor in anchors {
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

        if cfg.mode == .theremin || cfg.mode == .dualHandTheremin {
            bridge.handTracker.submitFrame(
                pixelBuffer: frame.capturedImage,
                depthBuffer: depthData?.depthMap,
                fallbackGrid: grid,
                gridWidth: bridge.motionAnalyzer.gridWidth,
                gridHeight: bridge.motionAnalyzer.gridHeight,
                timestamp: frame.timestamp,
                preferDualHand: cfg.mode == .dualHandTheremin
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

        bridge.lock.lock()
        if motion.motionMagnitude > 0.28 && (frame.timestamp - bridge.lastImpulseAt) > 0.14 {
            bridge.impulseCounter &+= 1
            bridge.lastImpulseAt = frame.timestamp
        }
        let imp = bridge.impulseCounter
        bridge.latestMotion = motion
        if cfg.mode == .environmentalOrchestra {
            bridge.latestOrchestra = orchVoices
        }
        let tp = bridge.touchPrimary
        let ts = bridge.touchSecondary
        bridge.lock.unlock()

        let mapped = SoundscapeMappingBuilder.buildControlPacket(
            config: cfg,
            motion: motion,
            hands: hands,
            orchestraVoices: orchVoices,
            touchPrimary: tp,
            touchSecondary: ts,
            impulseID: imp
        )
        bridge.dsp.updateControl(mapped.packet)

        bridge.lock.lock()
        bridge.latestHeadlineFreq = mapped.activeFrequencyHz
        bridge.latestHeadlineNote = mapped.activeNoteLabel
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
