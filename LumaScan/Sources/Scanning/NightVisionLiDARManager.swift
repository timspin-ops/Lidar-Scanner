import AVFoundation
import Combine
import CoreVideo
import Foundation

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

    nonisolated private let captureSession = AVCaptureSession()
    nonisolated private let depthOutput = AVCaptureDepthDataOutput()
    nonisolated private let sessionQueue = DispatchQueue(label: "com.lumascan.nightvision.lidar", qos: .userInteractive)
    nonisolated private let stateLock = NSLock()
    nonisolated private var isConfigured = false
    nonisolated private weak var sharedRenderer: PointCloudRenderer?

    func attachRenderer(_ renderer: PointCloudRenderer?) {
        self.renderer = renderer
        stateLock.lock()
        sharedRenderer = renderer
        stateLock.unlock()
    }

    func start() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureIfNeeded()
            if !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
            Task { @MainActor [weak self] in
                self?.isRunning = true
            }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
            Task { @MainActor [weak self] in
                self?.isRunning = false
            }
        }
    }

    nonisolated private func configureIfNeeded() {
        stateLock.lock()
        let alreadyConfigured = isConfigured
        stateLock.unlock()
        if alreadyConfigured { return }

        guard let device = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else {
            Task { @MainActor [weak self] in
                self?.statusMessage = "LiDAR depth sensor unavailable"
            }
            return
        }

        captureSession.beginConfiguration()
        captureSession.sessionPreset = .vga640x480

        if captureSession.canAddInput(input) {
            captureSession.addInput(input)
        }

        if captureSession.canAddOutput(depthOutput) {
            captureSession.addOutput(depthOutput)
            depthOutput.isFilteringEnabled = true
            depthOutput.alwaysDiscardsLateDepthData = true
            depthOutput.setDelegate(self, callbackQueue: sessionQueue)
        }

        captureSession.commitConfiguration()

        stateLock.lock()
        isConfigured = true
        stateLock.unlock()
    }

    nonisolated func depthDataOutput(
        _ output: AVCaptureDepthDataOutput,
        didOutput depthData: AVDepthData,
        timestamp: CMTime,
        connection: AVCaptureConnection
    ) {
        let converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let depthBuffer = converted.depthDataMap

        stateLock.lock()
        let r = sharedRenderer
        stateLock.unlock()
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
