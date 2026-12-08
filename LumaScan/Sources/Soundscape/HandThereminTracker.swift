import AVFoundation
import CoreVideo
import Foundation
import Vision
import simd

/// Tracks up to four simultaneous human hands via Vision pose estimation fused with
/// Rear LiDAR or Front TrueDepth depth data, plus close-range LiDAR dual-blob fallback.
final class HandThereminTracker {
    private let visionQueue = DispatchQueue(label: "com.timspinops.lumascan.handtracker", qos: .userInteractive)
    private let stateLock = NSLock()

    private var isProcessingVision = false
    private var latestSnapshot = HandTrackingSnapshot()
    private var slotStates = Array(repeating: TrackedHandState(), count: 4)
    private var slotLastSeen = Array(repeating: TimeInterval(0), count: 4)
    private var lastVisionTimestamp: TimeInterval = 0

    func reset() {
        stateLock.lock()
        defer { stateLock.unlock() }
        latestSnapshot = HandTrackingSnapshot()
        slotStates = Array(repeating: TrackedHandState(), count: 4)
        slotLastSeen = Array(repeating: TimeInterval(0), count: 4)
        lastVisionTimestamp = 0
    }

    func currentSnapshot() -> HandTrackingSnapshot {
        stateLock.lock()
        defer { stateLock.unlock() }
        return latestSnapshot
    }

    /// Runs Vision hand pose tracking asynchronously on `capturedImage` (up to 4 simultaneous hands)
    /// fused with LiDAR `depthBuffer` or Front TrueDepth `capturedDepthData`.
    func submitFrame(
        pixelBuffer: CVPixelBuffer,
        depthBuffer: CVPixelBuffer?,
        capturedDepthData: AVDepthData? = nil,
        fallbackGrid: [Float],
        gridWidth: Int,
        gridHeight: Int,
        timestamp: TimeInterval,
        maxHandCount: Int = 4,
        isFrontCamera: Bool = false,
        maxRangeMeters: Float = 0.36
    ) {
        stateLock.lock()
        if isProcessingVision {
            stateLock.unlock()
            return
        }
        isProcessingVision = true
        stateLock.unlock()

        let requestedCount = max(1, min(4, maxHandCount))

        visionQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.isProcessingVision = false
                self.stateLock.unlock()
            }

            let resolvedDepthBuffer: CVPixelBuffer?
            if let depthBuffer {
                resolvedDepthBuffer = depthBuffer
            } else if let capturedDepthData {
                let converted = capturedDepthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
                resolvedDepthBuffer = converted.depthDataMap
            } else {
                resolvedDepthBuffer = nil
            }

            let request = VNDetectHumanHandPoseRequest()
            request.maximumHandCount = requestedCount

            let orientation: CGImagePropertyOrientation = isFrontCamera ? .leftMirrored : .right
            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation, options: [:])
            try? handler.perform([request])
            let observations = request.results ?? []

            var rawHands: [TrackedHandState] = []
            for obs in observations {
                if let hand = self.extractHandState(
                    from: obs,
                    depthBuffer: resolvedDepthBuffer,
                    isFrontCamera: isFrontCamera
                ) {
                    rawHands.append(hand)
                }
            }

            var usedFallback = false
            let depthThreshold = max(0.24, maxRangeMeters + 0.14)

            if requestedCount >= 2 && rawHands.count < 2 && !isFrontCamera {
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
            } else if requestedCount == 1 && rawHands.isEmpty && !isFrontCamera {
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

            // Sort detected hands left-to-right for consistent channel assignment
            rawHands.sort { $0.screenPosition.x < $1.screenPosition.x }

            // Match detected hands to nearest existing active slots to prevent channel hopping
            var assignedSlot = [Int](repeating: -1, count: rawHands.count)
            var usedSlots = Set<Int>()

            for i in 0..<rawHands.count {
                var bestSlot = -1
                var bestDist: Float = 0.28
                for s in 0..<4 where !usedSlots.contains(s) && self.slotStates[s].detected {
                    let d = simd_length(rawHands[i].screenPosition - self.slotStates[s].screenPosition)
                    if d < bestDist {
                        bestDist = d
                        bestSlot = s
                    }
                }
                if bestSlot >= 0 {
                    assignedSlot[i] = bestSlot
                    usedSlots.insert(bestSlot)
                }
            }

            // Fill remaining new hands into free slots left-to-right
            for i in 0..<rawHands.count where assignedSlot[i] < 0 {
                if let free = (0..<4).first(where: { !usedSlots.contains($0) }) {
                    assignedSlot[i] = free
                    usedSlots.insert(free)
                }
            }

            for i in 0..<rawHands.count {
                let slot = assignedSlot[i]
                guard slot >= 0 && slot < 4 else { continue }
                var next = self.smoothHand(rawHands[i], previous: &self.slotStates[slot], dt: dt)
                next.slotIndex = slot
                self.slotStates[slot] = next
                self.slotLastSeen[slot] = timestamp
            }

            // Brief 0.22s hold-over grace so fast hand crossovers don't drop channels abruptly
            for s in 0..<4 where !usedSlots.contains(s) {
                if self.slotStates[s].detected && (timestamp - self.slotLastSeen[s]) > 0.22 {
                    self.slotStates[s].detected = false
                    self.slotStates[s].velocity = 0
                    self.slotStates[s].acceleration = 0
                }
            }

            let activeHands = self.slotStates.filter { $0.detected }
            if activeHands.isEmpty {
                self.latestSnapshot = HandTrackingSnapshot()
                return
            }

            let xSorted = activeHands.sorted { $0.screenPosition.x < $1.screenPosition.x }
            let primary = xSorted.last ?? TrackedHandState()
            let secondary = xSorted.count > 1 ? xSorted.first! : TrackedHandState()

            self.latestSnapshot = HandTrackingSnapshot(
                primaryHand: primary,
                secondaryHand: secondary,
                hands: activeHands,
                handCount: activeHands.count,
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
            slotIndex: 0,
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

        func makeHand(samples: inout [Float], posSum: SIMD2<Float>, weight: Float, slot: Int) -> TrackedHandState? {
            guard samples.count >= 3, weight > 0.01 else { return nil }
            samples.sort()
            let dist = samples[samples.count / 4]
            let center = posSum / weight
            return TrackedHandState(
                slotIndex: slot,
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
            rightHand: makeHand(samples: &rightSamples, posSum: rightPos, weight: rightWeight, slot: 1),
            leftHand: makeHand(samples: &leftSamples, posSum: leftPos, weight: leftWeight, slot: 0)
        )
    }

    // MARK: - Vision + Depth Fusion

    private func extractHandState(
        from observation: VNHumanHandPoseObservation,
        depthBuffer: CVPixelBuffer?,
        isFrontCamera: Bool
    ) -> TrackedHandState? {
        guard let points = try? observation.recognizedPoints(.all) else { return nil }

        let palmKeys: [VNHumanHandPoseObservation.JointName] = [.middleMCP, .indexMCP, .wrist]
        var palmPts: [SIMD2<Float>] = []
        for k in palmKeys {
            if let pt = points[k], pt.confidence > 0.18 {
                palmPts.append(SIMD2<Float>(Float(pt.location.x), Float(1.0 - pt.location.y)))
            }
        }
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
        if let depthBuffer,
           let sampled = sampleDepthMedian(atScreenPoint: center, depthBuffer: depthBuffer, isFrontCamera: isFrontCamera) {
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
            slotIndex: 0,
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
        depthBuffer: CVPixelBuffer,
        isFrontCamera: Bool
    ) -> Float? {
        CVPixelBufferLockBaseAddress(depthBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(depthBuffer) else { return nil }
        let w = CVPixelBufferGetWidth(depthBuffer)
        let h = CVPixelBufferGetHeight(depthBuffer)
        let floatsPerRow = CVPixelBufferGetBytesPerRow(depthBuffer) / MemoryLayout<Float>.stride
        let ptr = base.assumingMemoryBound(to: Float.self)

        let u = pt.y
        let v = isFrontCamera ? pt.x : (1.0 - pt.x)
        let cx = min(w - 1, max(0, Int(u * Float(w))))
        let cy = min(h - 1, max(0, Int(v * Float(h))))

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

        let posAlpha: Float = 0.44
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
            slotIndex: previous.slotIndex,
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
