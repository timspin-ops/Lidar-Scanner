import Accelerate
import CoreVideo
import Foundation
import simd

/// Real-time LiDAR depth-difference, zone velocity, tiny-movement amplification,
/// and 128-point FFT periodic movement analyzer.
final class LiDARMotionAnalyzer {
    let gridWidth = MotionAnalysisSnapshot.gridWidth   // 32
    let gridHeight = MotionAnalysisSnapshot.gridHeight // 24

    private let lock = NSLock()
    private var previousDepths: [Float] = []
    private var heatmapBuffer: [Float]
    private var lastTimestamp: TimeInterval?

    private var smoothedSpeed: Float = 0
    private var smoothedMagnitude: Float = 0
    private var smoothedSmoothness: Float = 1.0
    private var smoothedProximity: Float = 1.6
    private var smoothedComplexity: Float = 0.2
    private var previousSpeed: Float = 0
    private var previousCentroid: SIMD2<Float> = SIMD2<Float>(0.5, 0.5)

    // 128-point FFT ring buffer for detecting periodic waving / pendulum motion
    private let fftSize = 128
    private var signalHistory: [Float]
    private var dtHistory: [Float]
    private var historyWriteIndex = 0
    private var historyCount = 0
    private var framesSinceFFT = 0
    private var cachedDominantHz: Float = 0
    private var cachedPeriodicityConfidence: Float = 0
    private let dftSetup: OpaquePointer?

    // Environmental Orchestra tracked mesh / anchor state
    private struct TrackedAnchorState {
        var lastCenter: SIMD3<Float>
        var lastExtent: SIMD3<Float>
        var smoothedEnergy: Float
    }
    private var anchorStates: [UUID: TrackedAnchorState] = [:]

    init() {
        let count = gridWidth * gridHeight
        self.heatmapBuffer = [Float](repeating: 0, count: count)
        self.signalHistory = [Float](repeating: 0, count: fftSize)
        self.dtHistory = [Float](repeating: 1.0 / 30.0, count: fftSize)
        self.dftSetup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(fftSize), .FORWARD)
    }

    deinit {
        if let dftSetup {
            vDSP_DFT_DestroySetup(dftSetup)
        }
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        previousDepths.removeAll(keepingCapacity: true)
        heatmapBuffer = [Float](repeating: 0, count: gridWidth * gridHeight)
        lastTimestamp = nil
        smoothedSpeed = 0
        smoothedMagnitude = 0
        smoothedSmoothness = 1.0
        smoothedProximity = 1.6
        smoothedComplexity = 0.2
        previousSpeed = 0
        previousCentroid = SIMD2<Float>(0.5, 0.5)
        signalHistory = [Float](repeating: 0, count: fftSize)
        dtHistory = [Float](repeating: 1.0 / 30.0, count: fftSize)
        historyWriteIndex = 0
        historyCount = 0
        framesSinceFFT = 0
        cachedDominantHz = 0
        cachedPeriodicityConfidence = 0
        anchorStates.removeAll()
    }

    /// Extracts an upright portrait-aligned depth grid (`gridWidth × gridHeight`) from an ARKit depth buffer.
    nonisolated func extractPortraitDepthGrid(
        from depthBuffer: CVPixelBuffer,
        confidenceBuffer: CVPixelBuffer?
    ) -> [Float] {
        CVPixelBufferLockBaseAddress(depthBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthBuffer, .readOnly) }

        guard let depthBase = CVPixelBufferGetBaseAddress(depthBuffer) else {
            return [Float](repeating: 0, count: gridWidth * gridHeight)
        }

        let srcW = CVPixelBufferGetWidth(depthBuffer)
        let srcH = CVPixelBufferGetHeight(depthBuffer)
        let depthRowFloats = CVPixelBufferGetBytesPerRow(depthBuffer) / MemoryLayout<Float>.stride
        let depthPtr = depthBase.assumingMemoryBound(to: Float.self)

        var confPtr: UnsafePointer<UInt8>?
        var confRowBytes = 0
        if let confidenceBuffer {
            CVPixelBufferLockBaseAddress(confidenceBuffer, .readOnly)
            if let base = CVPixelBufferGetBaseAddress(confidenceBuffer) {
                confPtr = UnsafePointer(base.assumingMemoryBound(to: UInt8.self))
                confRowBytes = CVPixelBufferGetBytesPerRow(confidenceBuffer)
            }
        }
        defer {
            if let confidenceBuffer {
                CVPixelBufferUnlockBaseAddress(confidenceBuffer, .readOnly)
            }
        }

        var grid = [Float](repeating: 0, count: gridWidth * gridHeight)

        // Portrait screen (sx, sy) maps into landscape-right sensor via (u = sy, v = 1 - sx)
        for gy in 0..<gridHeight {
            let sy = (Float(gy) + 0.5) / Float(gridHeight)
            let sxCol = min(srcW - 1, max(0, Int(sy * Float(srcW))))
            for gx in 0..<gridWidth {
                let sx = (Float(gx) + 0.5) / Float(gridWidth)
                let syRow = min(srcH - 1, max(0, Int((1.0 - sx) * Float(srcH))))

                if let confPtr {
                    let conf = confPtr[syRow * confRowBytes + sxCol]
                    if conf == 0 {
                        grid[gy * gridWidth + gx] = 0
                        continue
                    }
                }

                let d = depthPtr[syRow * depthRowFloats + sxCol]
                grid[gy * gridWidth + gx] = (d.isFinite && d > 0.08 && d < 6.5) ? d : 0
            }
        }

        return grid
    }

    /// Processes a pre-extracted portrait depth grid (`width × height`) and updates all motion & FFT metrics.
    func processDepthGrid(
        _ depths: [Float],
        width: Int,
        height: Int,
        timestamp: TimeInterval,
        cameraForwardDelta: Float = 0,
        tinyMovementGain: Float = 1.0
    ) -> MotionAnalysisSnapshot {
        lock.lock()
        defer { lock.unlock() }

        let totalCount = min(depths.count, width * height)
        guard totalCount > 0 else {
            return MotionAnalysisSnapshot()
        }

        let dt: Float
        if let prevT = lastTimestamp {
            dt = max(1.0 / 120.0, min(0.25, Float(timestamp - prevT)))
        } else {
            dt = 1.0 / 30.0
        }
        lastTimestamp = timestamp

        if previousDepths.count != totalCount {
            previousDepths = depths
            heatmapBuffer = [Float](repeating: 0, count: gridWidth * gridHeight)
        }

        let gain = max(1.0, min(6.0, tinyMovementGain))
        let deadzoneMeters: Float = 0.004 / gain // tiny amplification drops threshold down to ~0.7mm

        var sumActiveEnergy: Float = 0
        var sumRawDelta: Float = 0
        var signedDeltaSum: Float = 0
        var validCells = 0
        var activeCells = 0
        var weightedPos = SIMD2<Float>.zero
        var minActiveDepth: Float = 5.0
        var weightedDepthSum: Float = 0
        var weightedDepthWeight: Float = 0

        // Accumulators for the 5 Spatial Zones
        var zoneEnergy = [Float](repeating: 0, count: 5)       // 0:L, 1:C, 2:R, 3:Near, 4:Far
        var zoneCount = [Int](repeating: 0, count: 5)
        var zoneActiveCount = [Int](repeating: 0, count: 5)
        var zonePeakActivity = [Float](repeating: 0, count: 5)
        var zoneMinDepth = [Float](repeating: 5.0, count: 5)
        var zoneCentroid = [SIMD2<Float>](repeating: .zero, count: 5)
        var zoneWeightSum = [Float](repeating: 0, count: 5)

        let invW = 1.0 / Float(max(1, width))
        let invH = 1.0 / Float(max(1, height))

        for idx in 0..<totalCount {
            let curr = depths[idx]
            let prev = previousDepths[idx]
            previousDepths[idx] = curr

            let gx = idx % width
            let gy = idx / width
            let nx = (Float(gx) + 0.5) * invW
            let ny = (Float(gy) + 0.5) * invH

            var cellActivity: Float = 0

            if curr > 0.08 && prev > 0.08 {
                validCells += 1
                // Subtract global camera approach/retreat so still walls stay quiet when moving slowly
                let signedDelta = (curr - prev) - cameraForwardDelta
                let absDelta = abs(signedDelta)
                sumRawDelta += absDelta
                signedDeltaSum += signedDelta

                if absDelta > deadzoneMeters {
                    let effective = (absDelta - deadzoneMeters) * gain
                    // Smooth soft saturation maps millimeters..0.25m deltas into 0...1 energy
                    cellActivity = tanhf(effective * 7.5)
                    activeCells += 1
                    sumActiveEnergy += cellActivity

                    let w = cellActivity
                    weightedPos += SIMD2<Float>(nx, ny) * w
                    minActiveDepth = min(minActiveDepth, curr)
                    weightedDepthSum += curr * w
                    weightedDepthWeight += w
                } else {
                    minActiveDepth = min(minActiveDepth, curr)
                }

                // Accumulate into Spatial Zones (L/C/R by X, Near/Far by depth)
                let hZone = nx < 0.35 ? 0 : (nx > 0.65 ? 2 : 1)
                zoneEnergy[hZone] += cellActivity
                zoneCount[hZone] += 1
                if cellActivity > 0.02 {
                    zoneActiveCount[hZone] += 1
                    zonePeakActivity[hZone] = max(zonePeakActivity[hZone], cellActivity)
                }
                zoneMinDepth[hZone] = min(zoneMinDepth[hZone], curr)
                zoneCentroid[hZone] += SIMD2<Float>(nx, ny) * max(0.02, cellActivity)
                zoneWeightSum[hZone] += max(0.02, cellActivity)

                let dZone = curr < 1.25 ? 3 : 4
                zoneEnergy[dZone] += cellActivity
                zoneCount[dZone] += 1
                if cellActivity > 0.02 {
                    zoneActiveCount[dZone] += 1
                    zonePeakActivity[dZone] = max(zonePeakActivity[dZone], cellActivity)
                }
                zoneMinDepth[dZone] = min(zoneMinDepth[dZone], curr)
                zoneCentroid[dZone] += SIMD2<Float>(nx, ny) * max(0.02, cellActivity)
                zoneWeightSum[dZone] += max(0.02, cellActivity)
            }

            if idx < heatmapBuffer.count {
                // Fast attack, smooth decay trail for futuristic heatmap
                let prevHeat = heatmapBuffer[idx]
                let rate: Float = cellActivity > prevHeat ? 0.55 : 0.22
                heatmapBuffer[idx] = prevHeat + (cellActivity - prevHeat) * rate
            }
        }

        let normFactor = Float(max(1, validCells))
        let activeFraction = Float(activeCells) / normFactor
        let rawMeanDelta = sumRawDelta / normFactor
        let instantMag = min(1.0, (sumActiveEnergy / normFactor) * 4.5 + activeFraction * 0.45)
        let instantSpeed = min(3.5, (rawMeanDelta * gain) / dt)

        let speedAccel = (instantSpeed - smoothedSpeed) / dt
        let accelMag = abs(instantSpeed - previousSpeed) / dt
        previousSpeed = instantSpeed

        smoothedMagnitude = smoothedMagnitude * 0.72 + instantMag * 0.28
        smoothedSpeed = smoothedSpeed * 0.68 + instantSpeed * 0.32

        let instantSmoothness = 1.0 / (1.0 + accelMag * 0.14)
        smoothedSmoothness = smoothedSmoothness * 0.78 + instantSmoothness * 0.22

        let measuredProx = weightedDepthWeight > 0.001
            ? (weightedDepthSum / weightedDepthWeight)
            : minActiveDepth
        let clampedProx = max(0.15, min(4.8, measuredProx))
        smoothedProximity = smoothedProximity * 0.72 + clampedProx * 0.28

        let centroid: SIMD2<Float>
        if weightedDepthWeight > 0.001 {
            centroid = weightedPos / weightedDepthWeight
        } else {
            centroid = SIMD2<Float>(0.5, 0.5)
        }
        let dirDelta = centroid - previousCentroid
        previousCentroid = centroid
        let direction = SIMD2<Float>(
            max(-1, min(1, (centroid.x - 0.5) * 2.0 + dirDelta.x * 4.0)),
            max(-1, min(1, (0.5 - centroid.y) * 2.0 - dirDelta.y * 4.0))
        )

        let approachVel = max(-2.5, min(2.5, -(signedDeltaSum / normFactor) / dt))

        // Harmonic complexity scales from multi-region distributed motion & energy variance
        let complexityInstant = min(1.0, activeFraction * 1.8 + smoothedMagnitude * 0.35)
        smoothedComplexity = smoothedComplexity * 0.80 + complexityInstant * 0.20

        // Push signed motion signal into 128-sample ring buffer for FFT periodic note extraction
        let oscSample = (signedDeltaSum / normFactor) * 18.0 + (centroid.x - 0.5) * smoothedMagnitude
        signalHistory[historyWriteIndex] = oscSample
        dtHistory[historyWriteIndex] = dt
        historyWriteIndex = (historyWriteIndex + 1) % fftSize
        historyCount = min(fftSize, historyCount + 1)
        framesSinceFFT += 1

        if historyCount >= 32 && framesSinceFFT >= 4 {
            framesSinceFFT = 0
            computeDominantFrequency()
        }

        // Build per-zone telemetry dictionary (active-cluster aware so a moving hand drives a zone cleanly)
        let zoneOrder: [SpatialZone] = [.left, .center, .right, .near, .far]
        var zoneMap: [SpatialZone: ZoneMotionMetrics] = [:]
        for (i, z) in zoneOrder.enumerated() {
            let cnt = Float(max(1, zoneCount[i]))
            let activeCnt = zoneActiveCount[i]
            let rawE: Float
            if activeCnt >= 2 {
                let activeMean = zoneEnergy[i] / Float(activeCnt)
                let coverageBoost = min(1.0, Float(activeCnt) / max(8.0, cnt * 0.08))
                rawE = min(1.0, (activeMean * 0.65 + zonePeakActivity[i] * 0.35) * (0.45 + 0.55 * coverageBoost))
            } else {
                rawE = min(1.0, (zoneEnergy[i] / cnt) * 3.8)
            }
            let cen = zoneWeightSum[i] > 0.001 ? (zoneCentroid[i] / zoneWeightSum[i]) : z.normalizedAnchor
            let prox = max(0.15, min(4.5, zoneMinDepth[i]))
            zoneMap[z] = ZoneMotionMetrics(
                energy: rawE,
                proximityMeters: prox,
                velocity: min(2.5, rawE * (1.2 + smoothedSpeed * 0.5)),
                verticalCenter: max(0, min(1, 1.0 - cen.y)),
                centroid: cen
            )
        }

        return MotionAnalysisSnapshot(
            motionMagnitude: smoothedMagnitude,
            rawMagnitude: min(1.0, rawMeanDelta * 16.0),
            motionSpeed: smoothedSpeed,
            motionAcceleration: speedAccel,
            motionDirection: direction,
            approachVelocity: approachVel,
            motionSmoothness: smoothedSmoothness,
            proximityMeters: smoothedProximity,
            harmonicComplexity: smoothedComplexity,
            dominantMotionHz: cachedDominantHz,
            periodicityConfidence: cachedPeriodicityConfidence,
            zones: zoneMap,
            heatmapWidth: gridWidth,
            heatmapHeight: gridHeight,
            heatmap: heatmapBuffer
        )
    }

    private func computeDominantFrequency() {
        guard let dftSetup else { return }

        let n = fftSize
        var ordered = [Float](repeating: 0, count: n)
        var dtSum: Float = 0

        let start = (historyWriteIndex - historyCount + n) % n
        for i in 0..<historyCount {
            let idx = (start + i) % n
            ordered[i] = signalHistory[idx]
            dtSum += dtHistory[idx]
        }

        let avgDt = max(1.0 / 120.0, dtSum / Float(max(1, historyCount)))
        let sampleRate = 1.0 / avgDt

        // Remove DC mean & apply Hann window over active samples
        var mean: Float = 0
        vDSP_meanv(ordered, 1, &mean, vDSP_Length(historyCount))
        for i in 0..<historyCount {
            let w = 0.5 * (1.0 - cosf(2.0 * .pi * Float(i) / Float(max(1, historyCount - 1))))
            ordered[i] = (ordered[i] - mean) * w
        }

        var inImag = [Float](repeating: 0, count: n)
        var outReal = [Float](repeating: 0, count: n)
        var outImag = [Float](repeating: 0, count: n)

        ordered.withUnsafeMutableBufferPointer { inR in
            inImag.withUnsafeMutableBufferPointer { inI in
                outReal.withUnsafeMutableBufferPointer { outR in
                    outImag.withUnsafeMutableBufferPointer { outI in
                        guard let pInR = inR.baseAddress,
                              let pInI = inI.baseAddress,
                              let pOutR = outR.baseAddress,
                              let pOutI = outI.baseAddress else { return }
                        vDSP_DFT_Execute(dftSetup, pInR, pInI, pOutR, pOutI)
                    }
                }
            }
        }

        let binWidth = sampleRate / Float(n)
        let minBin = max(1, Int(ceil(0.25 / binWidth)))
        let maxBin = min((n / 2) - 2, Int(floor(8.5 / binWidth)))
        guard maxBin > minBin else {
            cachedDominantHz = 0
            cachedPeriodicityConfidence = 0
            return
        }

        var totalMag: Float = 0
        var peakMag: Float = 0
        var peakBin = minBin
        var mags = [Float](repeating: 0, count: maxBin + 2)

        for k in minBin...maxBin {
            let mag = hypotf(outReal[k], outImag[k])
            mags[k] = mag
            totalMag += mag
            if mag > peakMag {
                peakMag = mag
                peakBin = k
            }
        }

        guard totalMag > 0.02, peakMag > 0.005 else {
            cachedDominantHz = 0
            cachedPeriodicityConfidence *= 0.8
            return
        }

        // Quadratic parabolic bin interpolation for sub-bin frequency precision
        let y0 = mags[max(minBin, peakBin - 1)]
        let y1 = mags[peakBin]
        let y2 = mags[min(maxBin, peakBin + 1)]
        let denom = y0 - 2.0 * y1 + y2
        let offset = abs(denom) > 1e-6 ? max(-0.5, min(0.5, 0.5 * (y0 - y2) / denom)) : 0
        let refinedBin = Float(peakBin) + offset

        let meanMag = totalMag / Float(max(1, maxBin - minBin + 1))
        let peakRatio = peakMag / max(1e-5, meanMag)
        let confidence = max(0, min(1, (peakRatio - 1.6) / 3.8))

        cachedDominantHz = refinedBin * binWidth
        cachedPeriodicityConfidence = cachedPeriodicityConfidence * 0.5 + confidence * 0.5
    }

    // MARK: - Environmental Orchestra Anchor & Deformation Tracking

    struct RawOrchestraAnchor {
        let id: UUID
        let role: OrchestraRole
        let label: String
        let worldCenter: SIMD3<Float>
        let extent: SIMD3<Float>
    }

    func updateOrchestraAnchors(
        _ anchors: [RawOrchestraAnchor],
        cameraTransform: simd_float4x4,
        dt: Float
    ) -> [OrchestraVoiceTelemetry] {
        lock.lock()
        defer { lock.unlock() }

        let safeDt = max(1.0 / 60.0, min(0.25, dt))
        let invCam = cameraTransform.inverse
        let camForward = -SIMD3<Float>(cameraTransform.columns.2.x, cameraTransform.columns.2.y, cameraTransform.columns.2.z)
        let camRight = SIMD3<Float>(cameraTransform.columns.0.x, cameraTransform.columns.0.y, cameraTransform.columns.0.z)

        var seenIDs = Set<UUID>()
        var results: [OrchestraVoiceTelemetry] = []
        results.reserveCapacity(anchors.count)

        for anchor in anchors {
            seenIDs.insert(anchor.id)
            let prev = anchorStates[anchor.id] ?? TrackedAnchorState(
                lastCenter: anchor.worldCenter,
                lastExtent: anchor.extent,
                smoothedEnergy: 0.25
            )

            let centerShift = simd_length(anchor.worldCenter - prev.lastCenter)
            let deformShift = simd_length(anchor.extent - prev.lastExtent)
            let motionBurst = min(1.0, (centerShift * 8.0 + deformShift * 12.0) / safeDt * 0.08)

            let toAnchor = anchor.worldCenter - SIMD3<Float>(
                cameraTransform.columns.3.x,
                cameraTransform.columns.3.y,
                cameraTransform.columns.3.z
            )
            let distance = max(0.3, simd_length(toAnchor))
            let dir = toAnchor / distance
            let forwardDot = simd_dot(dir, camForward)

            // Compute azimuth (-pi/2 left ... +pi/2 right) and normalized screen projection
            let localPos4 = invCam * SIMD4<Float>(anchor.worldCenter.x, anchor.worldCenter.y, anchor.worldCenter.z, 1.0)
            let azimuth = max(-1.0, min(1.0, atan2f(simd_dot(dir, camRight), max(0.1, forwardDot)) / (.pi * 0.45)))

            let sx: Float
            let sy: Float
            if localPos4.z < -0.15 {
                sx = max(0.06, min(0.94, 0.5 + (localPos4.x / (-localPos4.z * 0.95)) * 0.5))
                sy = max(0.12, min(0.88, 0.5 - (localPos4.y / (-localPos4.z * 1.25)) * 0.5))
            } else {
                sx = azimuth < 0 ? 0.08 : 0.92
                sy = 0.55
            }

            // Center-aim spotlight gating: pointing directly at an object brings its instrument forward
            let centerDistSq = (sx - 0.5) * (sx - 0.5) + (sy - 0.5) * (sy - 0.5)
            let spotlight = forwardDot > 0.25 ? expf(-centerDistSq * 5.0) : 0.0
            let distFactor = min(1.0, 1.4 / (1.0 + distance * 0.45))
            let targetEnergy = min(1.0, max(spotlight * distFactor * 0.85, motionBurst * 0.95 + spotlight * 0.12))
            let smoothedEnergy = prev.smoothedEnergy * 0.78 + targetEnergy * 0.22

            anchorStates[anchor.id] = TrackedAnchorState(
                lastCenter: anchor.worldCenter,
                lastExtent: anchor.extent,
                smoothedEnergy: smoothedEnergy
            )

            // Distance & deformation modulate harmonic pitch offset gracefully
            let pitchRatio = max(0.5, min(2.0, 1.5 - distance * 0.16 + deformShift * 1.5))
            let freq = anchor.role.baseFrequencyHz * pitchRatio

            results.append(
                OrchestraVoiceTelemetry(
                    id: anchor.id.uuidString,
                    role: anchor.role,
                    label: anchor.label,
                    screenPosition: SIMD2<Float>(sx, sy),
                    azimuth: azimuth,
                    distanceMeters: distance,
                    energy: smoothedEnergy,
                    frequencyHz: freq
                )
            )
        }

        // Prune expired anchors
        for key in anchorStates.keys where !seenIDs.contains(key) {
            anchorStates.removeValue(forKey: key)
        }

        // Deduplicate by role (keep clearest spotlight anchor per instrument role) so surfaces never clash
        var bestByRole: [OrchestraRole: OrchestraVoiceTelemetry] = [:]
        for item in results {
            if let existing = bestByRole[item.role] {
                if item.energy > existing.energy {
                    bestByRole[item.role] = item
                }
            } else {
                bestByRole[item.role] = item
            }
        }
        var deduped = Array(bestByRole.values)
        deduped.sort { $0.energy > $1.energy }
        return deduped
    }
}
