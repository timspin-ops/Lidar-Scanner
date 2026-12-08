import CoreVideo
import Foundation
import Vision
import simd

/// Tracks up to two human hands using Vision pose detection fused with LiDAR depth,
/// plus automatic foreground LiDAR blob fallback for dark rooms / Theremin play.
final class HandThereminTracker {
    private let visionQueue = DispatchQueue(label: "com.timspinops.lumascan.handtracker", qos: .userInteractive)
    private let stateLock = NSLock()

    private var isProcessingVision = false
    private var latestSnapshot = HandTrackingSnapshot()
    private var previousPrimary = TrackedHandState()
    private var previousSecondary = TrackedHandState()
    private var lastVisionTimestamp: TimeInterval = 0

    func reset() {
        stateLock.lock()
        defer { stateLock.unlock() }
        latestSnapshot = HandTrackingSnapshot()
        previousPrimary = TrackedHandState()
        previousSecondary = TrackedHandState()
        lastVisionTimestamp = 0
    }

    func currentSnapshot() -> HandTrackingSnapshot {
        stateLock.lock()
        defer { stateLock.unlock() }
        return latestSnapshot
    }

    /// Runs Vision hand pose tracking asynchronously on `capturedImage` fused with `depthBuffer`,
    /// or computes a fast LiDAR foreground fallback when no hand skeleton is detected.
    func submitFrame(
        pixelBuffer: CVPixelBuffer,
        depthBuffer: CVPixelBuffer?,
        fallbackGrid: [Float],
        gridWidth: Int,
        gridHeight: Int,
        timestamp: TimeInterval,
        preferDualHand: Bool
    ) {
        stateLock.lock()
        if isProcessingVision {
            stateLock.unlock()
            return
        }
        isProcessingVision = true
        stateLock.unlock()

        visionQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.isProcessingVision = false
                self.stateLock.unlock()
            }

            let request = VNDetectHumanHandPoseRequest()
            request.maximumHandCount = preferDualHand ? 2 : 1

            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .right, options: [:])
            do {
                try handler.perform([request])
            } catch {
                self.applyDepthFallback(
                    fallbackGrid: fallbackGrid,
                    gridWidth: gridWidth,
                    gridHeight: gridHeight,
                    timestamp: timestamp
                )
                return
            }

            let observations = request.results ?? []
            if observations.isEmpty {
                self.applyDepthFallback(
                    fallbackGrid: fallbackGrid,
                    gridWidth: gridWidth,
                    gridHeight: gridHeight,
                    timestamp: timestamp
                )
                return
            }

            var rawHands: [TrackedHandState] = []
            for obs in observations {
                if let hand = self.extractHandState(from: obs, depthBuffer: depthBuffer) {
                    rawHands.append(hand)
                }
            }

            if rawHands.isEmpty {
                self.applyDepthFallback(
                    fallbackGrid: fallbackGrid,
                    gridWidth: gridWidth,
                    gridHeight: gridHeight,
                    timestamp: timestamp
                )
                return
            }

            // Consistent left/right assignment for dual-hand performance:
            // Right-most hand = Hand A (Pitch), Left-most hand = Hand B (Volume & Timbre)
            rawHands.sort { $0.screenPosition.x > $1.screenPosition.x }

            self.stateLock.lock()
            let dt = max(1.0 / 60.0, min(0.25, Float(timestamp - self.lastVisionTimestamp)))
            self.lastVisionTimestamp = timestamp

            let primary = self.smoothHand(rawHands[0], previous: &self.previousPrimary, dt: dt)
            var secondary = TrackedHandState()
            if rawHands.count > 1 {
                secondary = self.smoothHand(rawHands[1], previous: &self.previousSecondary, dt: dt)
            } else {
                self.previousSecondary.detected = false
            }

            self.latestSnapshot = HandTrackingSnapshot(
                primaryHand: primary,
                secondaryHand: secondary,
                handCount: rawHands.count,
                usedDepthFallback: false
            )
            self.stateLock.unlock()
        }
    }

    private func extractHandState(
        from observation: VNHumanHandPoseObservation,
        depthBuffer: CVPixelBuffer?
    ) -> TrackedHandState? {
        guard let points = try? observation.recognizedPoints(.all) else { return nil }

        let palmKeys: [VNHumanHandPoseObservation.JointName] = [.middleMCP, .indexMCP, .wrist]
        var palmPts: [SIMD2<Float>] = []
        for k in palmKeys {
            if let pt = points[k], pt.confidence > 0.25 {
                // Vision .right normalized coordinates -> portrait top-left screen (0...1)
                palmPts.append(SIMD2<Float>(Float(pt.location.x), Float(1.0 - pt.location.y)))
            }
        }
        guard !palmPts.isEmpty else { return nil }

        var center = SIMD2<Float>.zero
        for p in palmPts { center += p }
        center /= Float(palmPts.count)

        let depth: Float
        if let depthBuffer, let sampled = sampleDepthMedian(atScreenPoint: center, depthBuffer: depthBuffer) {
            depth = sampled
        } else {
            // Monocular fallback scale using apparent hand span
            let wrist = points[.wrist]
            let tip = points[.middleTip]
            if let w = wrist, let t = tip, w.confidence > 0.2, t.confidence > 0.2 {
                let span = hypotf(Float(t.location.x - w.location.x), Float(t.location.y - w.location.y))
                depth = max(0.18, min(1.8, 0.14 / max(0.05, span)))
            } else {
                depth = 0.60
            }
        }

        var pinchOpenness: Float = 0.5
        if let thumb = points[.thumbTip], let index = points[.indexTip],
           thumb.confidence > 0.2, index.confidence > 0.2 {
            let pinchDist = hypotf(
                Float(thumb.location.x - index.location.x),
                Float(thumb.location.y - index.location.y)
            )
            pinchOpenness = max(0, min(1, (pinchDist - 0.02) / 0.14))
        }

        return TrackedHandState(
            detected: true,
            screenPosition: center,
            distanceMeters: max(0.14, min(2.0, depth)),
            heightNormalized: max(0, min(1, 1.0 - center.y)),
            velocity: 0,
            acceleration: 0,
            pinchOpenness: pinchOpenness
        )
    }

    private func sampleDepthMedian(
        atScreenPoint pt: SIMD2<Float>,
        depthBuffer: CVPixelBuffer
    ) -> Float? {
        CVPixelBufferLockBaseAddress(depthBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(depthBuffer) else { return nil }
        let w = CVPixelBufferGetWidth(depthBuffer)
        let h = CVPixelBufferGetHeight(depthBuffer)
        let floatsPerRow = CVPixelBufferGetBytesPerRow(depthBuffer) / MemoryLayout<Float>.stride
        let ptr = base.assumingMemoryBound(to: Float.self)

        // Portrait screen (sx, sy) -> sensor (u = sy, v = 1 - sx)
        let cx = min(w - 1, max(0, Int(pt.y * Float(w))))
        let cy = min(h - 1, max(0, Int((1.0 - pt.x) * Float(h))))

        var samples: [Float] = []
        samples.reserveCapacity(25)
        for dy in -2...2 {
            for dx in -2...2 {
                let x = min(w - 1, max(0, cx + dx))
                let y = min(h - 1, max(0, cy + dy))
                let d = ptr[y * floatsPerRow + x]
                if d.isFinite && d > 0.10 && d < 2.2 {
                    samples.append(d)
                }
            }
        }
        guard !samples.isEmpty else { return nil }
        samples.sort()
        // Use lower-quartile bias so background behind fingers doesn't pull depth away
        return samples[samples.count / 4]
    }

    private func applyDepthFallback(
        fallbackGrid: [Float],
        gridWidth: Int,
        gridHeight: Int,
        timestamp: TimeInterval
    ) {
        var nearestDepth: Float = 1.25
        var weightedPos = SIMD2<Float>.zero
        var weightSum: Float = 0

        if fallbackGrid.count == gridWidth * gridHeight {
            for gy in 0..<gridHeight {
                for gx in 0..<gridWidth {
                    let d = fallbackGrid[gy * gridWidth + gx]
                    if d > 0.12 && d < 1.15 {
                        let w = max(0, 1.15 - d)
                        nearestDepth = min(nearestDepth, d)
                        weightedPos += SIMD2<Float>(
                            (Float(gx) + 0.5) / Float(gridWidth),
                            (Float(gy) + 0.5) / Float(gridHeight)
                        ) * w
                        weightSum += w
                    }
                }
            }
        }

        stateLock.lock()
        defer { stateLock.unlock() }

        let dt = max(1.0 / 60.0, min(0.25, Float(timestamp - lastVisionTimestamp)))
        lastVisionTimestamp = timestamp

        if weightSum > 0.08 {
            let center = weightedPos / weightSum
            let raw = TrackedHandState(
                detected: true,
                screenPosition: center,
                distanceMeters: nearestDepth,
                heightNormalized: max(0, min(1, 1.0 - center.y)),
                velocity: 0,
                acceleration: 0,
                pinchOpenness: 0.6
            )
            let primary = smoothHand(raw, previous: &previousPrimary, dt: dt)
            previousSecondary.detected = false
            latestSnapshot = HandTrackingSnapshot(
                primaryHand: primary,
                secondaryHand: TrackedHandState(),
                handCount: 1,
                usedDepthFallback: true
            )
        } else {
            previousPrimary.detected = false
            previousSecondary.detected = false
            latestSnapshot = HandTrackingSnapshot(
                primaryHand: TrackedHandState(),
                secondaryHand: TrackedHandState(),
                handCount: 0,
                usedDepthFallback: false
            )
        }
    }

    private func smoothHand(
        _ raw: TrackedHandState,
        previous: inout TrackedHandState,
        dt: Float
    ) -> TrackedHandState {
        if !previous.detected {
            previous = raw
            return raw
        }

        let posAlpha: Float = 0.42
        let depthAlpha: Float = 0.36

        let smoothedPos = previous.screenPosition * (1 - posAlpha) + raw.screenPosition * posAlpha
        let smoothedDepth = previous.distanceMeters * (1 - depthAlpha) + raw.distanceMeters * depthAlpha

        let dx = (smoothedPos.x - previous.screenPosition.x) * 1.2
        let dy = (smoothedPos.y - previous.screenPosition.y) * 1.6
        let dz = (smoothedDepth - previous.distanceMeters)
        let instVel = min(4.0, sqrtf(dx * dx + dy * dy + dz * dz) / dt)
        let smoothVel = previous.velocity * 0.65 + instVel * 0.35

        let instAccel = min(15.0, abs(smoothVel - previous.velocity) / dt)
        let smoothAccel = previous.acceleration * 0.65 + instAccel * 0.35

        let updated = TrackedHandState(
            detected: true,
            screenPosition: smoothedPos,
            distanceMeters: smoothedDepth,
            heightNormalized: max(0, min(1, 1.0 - smoothedPos.y)),
            velocity: smoothVel,
            acceleration: smoothAccel,
            pinchOpenness: previous.pinchOpenness * 0.5 + raw.pinchOpenness * 0.5
        )
        previous = updated
        return updated
    }
}
