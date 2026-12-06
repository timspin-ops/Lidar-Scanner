import AVFoundation
import Combine
import CoreMedia
import CoreVideo
import Foundation

private final class NightCaptureState: @unchecked Sendable {
    let lock = NSLock()
    let captureSession = AVCaptureSession()
    let depthOutput = AVCaptureDepthDataOutput()
    let sessionQueue = DispatchQueue(label: "com.lumascan.nightvision.lidar", qos: .userInteractive)
    var isConfigured = false
    weak var sharedRenderer: PointCloudRenderer?
}

/// Pure-LiDAR live depth streamer using AVCaptureDevice.builtInLiDARDepthCamera.
/// Emits filtered metric Float32 depth frames directly to Metal in pitch-black darkness
/// without relying on RGB camera illumination or displaying any camera feed.
@MainActor
final class NightVisionLiDARManager: NSObject, ObservableObject, AVCaptureDepthDataOutputDelegate {
    @Published private(set) var isRunning = false
    @Published private(set) var centerDistanceMeters: Float?
    @Published private(set) var nearestDistanceMeters: Float?
    @Published private(set) var statusMessage: String = "Infrared LiDAR Active · Camera Off"

    weak var renderer: PointCloudRenderer?

    nonisolated private let state = NightCaptureState()

    func attachRenderer(_ renderer: PointCloudRenderer?) {
        self.renderer = renderer
        state.lock.lock()
        state.sharedRenderer = renderer
        state.lock.unlock()
    }

    func start() {
        let captureState = state
        captureState.sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureIfNeeded()
            if !captureState.captureSession.isRunning {
                captureState.captureSession.startRunning()
            }
            Task { @MainActor [weak self] in
                self?.isRunning = true
            }
        }
    }

    func stop() {
        let captureState = state
        captureState.sessionQueue.async { [weak self] in
            if captureState.captureSession.isRunning {
                captureState.captureSession.stopRunning()
            }
            Task { @MainActor [weak self] in
                self?.isRunning = false
            }
        }
    }

    nonisolated private func configureIfNeeded() {
        state.lock.lock()
        let alreadyConfigured = state.isConfigured
        state.lock.unlock()
        if alreadyConfigured { return }

        guard let device = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else {
            Task { @MainActor [weak self] in
                self?.statusMessage = "LiDAR depth sensor unavailable"
            }
            return
        }

        state.captureSession.beginConfiguration()
        state.captureSession.sessionPreset = .vga640x480

        if state.captureSession.canAddInput(input) {
            state.captureSession.addInput(input)
        }

        if state.captureSession.canAddOutput(state.depthOutput) {
            state.captureSession.addOutput(state.depthOutput)
            state.depthOutput.isFilteringEnabled = true
            state.depthOutput.alwaysDiscardsLateDepthData = true
            state.depthOutput.setDelegate(self, callbackQueue: state.sessionQueue)
        }

        state.captureSession.commitConfiguration()

        state.lock.lock()
        state.isConfigured = true
        state.lock.unlock()
    }

    nonisolated func depthDataOutput(
        _ output: AVCaptureDepthDataOutput,
        didOutput depthData: AVDepthData,
        timestamp: CMTime,
        connection: AVCaptureConnection
    ) {
        let converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let depthBuffer = converted.depthDataMap

        state.lock.lock()
        let r = state.sharedRenderer
        state.lock.unlock()
        r?.updateNightDepthFrame(depthBuffer)

        CVPixelBufferLockBaseAddress(depthBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(depthBuffer) else { return }

        let w = CVPixelBufferGetWidth(depthBuffer)
        let h = CVPixelBufferGetHeight(depthBuffer)
        let strideBytes = CVPixelBufferGetBytesPerRow(depthBuffer)

        var centerSamples: [Float] = []
        let cx = w / 2
        let cy = h / 2
        for dy in stride(from: -10, through: 10, by: 5) {
            for dx in stride(from: -10, through: 10, by: 5) {
                let x = min(max(0, cx + dx), w - 1)
                let y = min(max(0, cy + dy), h - 1)
                let val = base.advanced(by: y * strideBytes).assumingMemoryBound(to: Float32.self)[x]
                if val.isFinite, val > 0.12, val < 6.0 {
                    centerSamples.append(val)
                }
            }
        }
        centerSamples.sort()
        let centerDist = centerSamples.isEmpty ? nil : centerSamples[centerSamples.count / 2]

        var nearest: Float = 99
        for y in stride(from: 8, to: h - 8, by: 12) {
            let row = base.advanced(by: y * strideBytes).assumingMemoryBound(to: Float32.self)
            for x in stride(from: 8, to: w - 8, by: 12) {
                let val = row[x]
                if val.isFinite, val > 0.15, val < nearest {
                    nearest = val
                }
            }
        }
        let minDist: Float? = nearest < 10.0 ? nearest : nil

        Task { @MainActor [weak self] in
            self?.centerDistanceMeters = centerDist
            self?.nearestDistanceMeters = minDist
        }
    }
}
