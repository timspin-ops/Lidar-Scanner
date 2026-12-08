import CoreVideo
import Foundation
import Vision
import simd

/// Tracks up to two human hands using Vision pose detection fused with LiDAR depth,
/// plus automatic close-range dual-blob LiDAR depth segmentation when hands are very close
/// or in low light.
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
    /// supplemented by left/right close-range LiDAR depth blobs so 1ft single & dual-hand play works reliably.
    func submitFrame(
        pixelBuffer: CVPixelBuffer,
        depthBuffer: CVPixelBuffer?,
        fallbackGrid: [Float],
        gridWidth: Int,
        gridHeight: Int,
        timestamp: TimeInterval,
        preferDualHand: Bool,
        maxRangeMeters: Float = 0.36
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

            var observations: [VNHumanHandPoseObservation] = []
            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .right, options: [:])
            try? handler.perform([request])
            observations = request.results ?? []

            var rawHands: [TrackedHandState] = []
            for obs in observations {
                if let hand = self.extractHandState(from: obs, depthBuffer: depthBuffer) {
                    rawHands.append(hand)
                }
            }

            var usedFallback = false
            let depthThreshold = max(0.24, maxRangeMeters + 0.14)

            if preferDualHand {
                if rawHands.count < 2 {
                    let blobs = Self.extractDualDepthBlobs(
                        fallbackGrid: fallbackGrid,
                        gridWidth: gridWidth,
                        gridHeight: gridHeight,
                        maxRangeMeters: depthThreshold
                    )
                    if rawHands.isEmpty {
                        if let r = blobs.rightHand { rawHands.append(r); usedFallback = true }
                        if let l = blobs.leftHand { rawHands.append(l); usedFallback = true }
                    } else if rawHands.count == 1 {
                        let existing = rawHands[0]
                        if existing.screenPosition.x >= 0.5, let l = blobs.leftHand {
                            rawHands.append(l)
                            usedFallback = true
                        } else if existing.screenPosition.x < 0.5, let r = blobs.rightHand {
                            rawHands.append(r)
                            usedFallback = true
                        }
                    }
                }
            } else if rawHands.isEmpty {
                if let nearest = Self.extractNearestForegroundBlob(
                    fallbackGrid: fallbackGrid,
                    gridWidth: gridWidth,
                    gridHeight: gridHeight,
                    maxRangeMeters: depthThreshold
                ) {
                    rawHands.append(nearest)
                    usedFallback = true
                }
            }

            self.stateLock.lock()
            defer { self.stateLock.unlock() }

            let dt = max(1.0 / 60.0, min(0.25, Float(timestamp - self.lastVisionTimestamp)))
            self.lastVisionTimestamp = timestamp

            if rawHands.isEmpty {
                self.previousPrimary.detected = false
                self.previousSecondary.detected = false
                self.latestSnapshot = HandTrackingSnapshot()
                return
            }

            // Right-most hand = Hand A (Pitch), Left-most hand = Hand B (Volume & Timbre)
            rawHands.sort { $0.screenPosition.x > $1.screenPosition.x }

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
                usedDepthFallback: usedFallback
            )
        }
    }

    // MARK: - LiDAR Foreground Blob Segmentation (Testable)

    static func extractNearestForegroundBlob(
        fallbackGrid: [Float],
        gridWidth: Int,
        gridHeight: Int,
        maxRangeMeters: Float
    ) -> TrackedHandState? {
        guard fallbackGrid.count == gridWidth * gridHeight, gridWidth > 0, gridHeight > 0 else {
            return nil
        }

        var samples: [Float] = []
        var weightedPos = SIMD2<Float>.zero
        var weightSum: Float = 0

        for gy in 0..<gridHeight {
            for gx in 0..<gridWidth {
                let d = fallbackGrid[gy * gridWidth + gx]
                if d > 0.06 && d <= maxRangeMeters {
                    let w = max(0.05, maxRangeMeters - d)
                    samples.append(d)
                    weightedPos += SIMD2<Float>(
                        (Float(gx) + 0.5) / Float(gridWidth),
                        (Float(gy) + 0.5) / Float(gridHeight)
                    ) * w
                    weightSum += w
                }
            }
        }

        guard samples.count >= 3, weightSum > 0.01 else { return nil }
        samples.sort()
        let dist = samples[samples.count / 4]
        let center = weightedPos / weightSum
        return TrackedHandState(
            detected: true,
            screenPosition: center,
            distanceMeters: dist,
            heightNormalized: max(0, min(1, 1.0 - center.y)),
            velocity: 0,
            acceleration: 0,
            pinchOpenness: 0.6
        )
    }

    static func extractDualDepthBlobs(
        fallbackGrid: [Float],
        gridWidth: Int,
        gridHeight: Int,
        maxRangeMeters: Float
    ) -> (rightHand: TrackedHandState?, leftHand: TrackedHandState?) {
        guard fallbackGrid.count == gridWidth * gridHeight, gridWidth > 0, gridHeight > 0 else {
            return (nil, nil)
        }

        var leftSamples: [Float] = []
        var leftPos = SIMD2<Float>.zero
        var leftWeight: Float = 0

        var rightSamples: [Float] = []
        var rightPos = SIMD2<Float>.zero
        var rightWeight: Float = 0

        let splitCol = gridWidth / 2
        for gy in 0..<gridHeight {
            for gx in 0..<gridWidth {
                let d = fallbackGrid[gy * gridWidth + gx]
                guard d > 0.06 && d <= maxRangeMeters else { continue }
                let w = max(0.05, maxRangeMeters - d)
                let pt = SIMD2<Float>(
                    (Float(gx) + 0.5) / Float(gridWidth),
                    (Float(gy) + 0.5) / Float(gridHeight)
                )
                if gx < splitCol {
                    leftSamples.append(d)
                    leftPos += pt * w
                    leftWeight += w
                } else {
                    rightSamples.append(d)
                    rightPos += pt * w
                    rightWeight += w
                }
            }
        }

        func makeHand(samples: inout [Float], posSum: SIMD2<Float>, weight: Float) -> TrackedHandState? {
            guard samples.count >= 3, weight > 0.01 else { return nil }
            samples.sort()
            let dist = samples[samples.count / 4]
            let center = posSum / weight
            return TrackedHandState(
                detected: true,
                screenPosition: center,
                distanceMeters: dist,
                heightNormalized: max(0, min(1, 1.0 - center.y)),
                velocity: 0,
                acceleration: 0,
                pinchOpenness: 0.6
            )
        }

        return (
            rightHand: makeHand(samples: &rightSamples, posSum: rightPos, weight: rightWeight),
            leftHand: makeHand(samples: &leftSamples, posSum: leftPos, weight: leftWeight)
        )
    }

    // MARK: - Vision + Depth Fusion

    private func extractHandState(
        from observation: VNHumanHandPoseObservation,
        depthBuffer: CVPixelBuffer?
    ) -> TrackedHandState? {
        guard let points = try? observation.recognizedPoints(.all) else { return nil }

        let palmKeys: [VNHumanHandPoseObservation.JointName] = [.middleMCP, .indexMCP, .wrist]
        var palmPts: [SIMD2<Float>] = []
        for k in palmKeys {
            if let pt = points[k], pt.confidence > 0.18 {
                palmPts.append(SIMD2<Float>(Float(pt.location.x), Float(1.0 - pt.location.y)))
            }
        }
        // Fallback to ANY visible finger/knuckle joint when close-up palm/wrist is partially cropped
        if palmPts.isEmpty {
            for (_, pt) in points where pt.confidence > 0.15 {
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
            let wrist = points[.wrist]
            let tip = points[.middleTip]
            if let w = wrist, let t = tip, w.confidence > 0.15, t.confidence > 0.15 {
                let span = hypotf(Float(t.location.x - w.location.x), Float(t.location.y - w.location.y))
                depth = max(0.08, min(1.8, 0.14 / max(0.05, span)))
            } else {
                depth = 0.28
            }
        }

        var pinchOpenness: Float = 0.5
        if let thumb = points[.thumbTip], let index = points[.indexTip],
           thumb.confidence > 0.15, index.confidence > 0.15 {
            let pinchDist = hypotf(
                Float(thumb.location.x - index.location.x),
                Float(thumb.location.y - index.location.y)
            )
            pinchOpenness = max(0, min(1, (pinchDist - 0.02) / 0.14))
        }

        return TrackedHandState(
            detected: true,
            screenPosition: center,
            distanceMeters: max(0.06, min(2.0, depth)),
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

        let cx = min(w - 1, max(0, Int(pt.y * Float(w))))
        let cy = min(h - 1, max(0, Int((1.0 - pt.x) * Float(h))))

        var samples: [Float] = []
        samples.reserveCapacity(25)
        for dy in -2...2 {
            for dx in -2...2 {
                let x = min(w - 1, max(0, cx + dx))
                let y = min(h - 1, max(0, cy + dy))
                let d = ptr[y * floatsPerRow + x]
                if d.isFinite && d > 0.06 && d < 2.2 {
                    samples.append(d)
                }
            }
        }
        guard !samples.isEmpty else { return nil }
        samples.sort()
        return samples[samples.count / 4]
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
        let depthAlpha: Float = 0.38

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
