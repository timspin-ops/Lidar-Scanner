import ARKit
import CoreVideo
import Foundation
import Vision
import simd

/// Tracks human facial expressions via Front TrueDepth (`ARFaceAnchor`) or full-body + facial
/// gestures via Rear Camera + LiDAR (`VNDetectHumanBodyPoseRequest` + `VNDetectFaceLandmarksRequest`).
final class ExpressionTracker: @unchecked Sendable {
    private let visionQueue = DispatchQueue(label: "com.timspinops.lumascan.expression", qos: .userInteractive)
    private let lock = NSLock()

    private var state = ExpressionState()
    private var isProcessingRear = false
    private var previousWristCenter: SIMD2<Float>?
    private var previousTimestamp: TimeInterval = 0

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        state = ExpressionState()
        previousWristCenter = nil
        previousTimestamp = 0
    }

    func currentState() -> ExpressionState {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    #if !targetEnvironment(simulator)
    func updateFromFaceAnchor(_ faceAnchor: ARFaceAnchor, cameraTransform: simd_float4x4) {
        let shapes = faceAnchor.blendShapes
        let smileL = shapes[.mouthSmileLeft]?.floatValue ?? 0
        let smileR = shapes[.mouthSmileRight]?.floatValue ?? 0
        let frownL = shapes[.mouthFrownLeft]?.floatValue ?? 0
        let frownR = shapes[.mouthFrownRight]?.floatValue ?? 0
        let browDownL = shapes[.browDownLeft]?.floatValue ?? 0
        let browDownR = shapes[.browDownRight]?.floatValue ?? 0
        let jawOpen = shapes[.jawOpen]?.floatValue ?? 0
        let browUp = shapes[.browInnerUp]?.floatValue ?? 0

        let rawSmile = min(1.0, 0.5 * (smileL + smileR) * 1.35)
        let rawFrown = min(1.0, max(0.5 * (frownL + frownR) * 1.45, 0.5 * (browDownL + browDownR) * 0.95))
        let rawMouth = min(1.0, jawOpen * 1.35)
        let rawBrow = min(1.0, browUp * 1.35)

        let facePos = SIMD3<Float>(
            faceAnchor.transform.columns.3.x,
            faceAnchor.transform.columns.3.y,
            faceAnchor.transform.columns.3.z
        )
        let camPos = SIMD3<Float>(
            cameraTransform.columns.3.x,
            cameraTransform.columns.3.y,
            cameraTransform.columns.3.z
        )
        let dist = max(0.18, min(2.0, simd_length(facePos - camPos)))
        // Head roll tilt (-1 left ... +1 right)
        let rollTilt = max(-1.0, min(1.0, faceAnchor.transform.columns.0.y * 2.2))

        lock.lock()
        defer { lock.unlock() }

        let a: Float = 0.28
        let s = state.detected ? (state.smileAmount * (1 - a) + rawSmile * a) : rawSmile
        let f = state.detected ? (state.frownAmount * (1 - a) + rawFrown * a) : rawFrown
        let m = state.detected ? (state.mouthOpenAmount * (1 - a) + rawMouth * a) : rawMouth
        let b = state.detected ? (state.browRaiseAmount * (1 - a) + rawBrow * a) : rawBrow
        let t = state.detected ? (state.headTilt * (1 - a) + rollTilt * a) : rollTilt
        let d = state.detected ? (state.distanceMeters * (1 - a) + dist * a) : dist

        state = ExpressionState(
            detected: faceAnchor.isTracked,
            source: .frontTrueDepth,
            smileAmount: s,
            frownAmount: f,
            mouthOpenAmount: m,
            browRaiseAmount: b,
            headTilt: t,
            distanceMeters: d,
            armSpread: 0,
            armHeight: 0.5,
            bodyEnergy: max(m, max(s, f)),
            moodLabel: Self.describeMood(smile: s, frown: f, mouth: m, brow: b, spread: 0)
        )
    }
    #endif

    func submitRearPersonFrame(
        pixelBuffer: CVPixelBuffer,
        depthBuffer: CVPixelBuffer?,
        timestamp: TimeInterval
    ) {
        lock.lock()
        if isProcessingRear {
            lock.unlock()
            return
        }
        isProcessingRear = true
        lock.unlock()

        visionQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.lock()
                self.isProcessingRear = false
                self.lock.unlock()
            }

            let bodyReq = VNDetectHumanBodyPoseRequest()
            let faceReq = VNDetectFaceLandmarksRequest()
            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .right, options: [:])
            do {
                try handler.perform([bodyReq, faceReq])
            } catch {
                return
            }

            var detected = false
            var armSpread: Float = 0
            var armHeight: Float = 0.5
            var bodyEnergy: Float = 0
            var headTilt: Float = 0
            var swipeVelX: Float = 0
            var subjectCenter = SIMD2<Float>(0.5, 0.5)
            var skeleton = BodySkeletonJoints()
            var poseAngles = BodyPoseAngles()

            if let body = bodyReq.results?.first,
               let pts = try? body.recognizedPoints(.all) {
                detected = true

                func jointPt(_ name: VNHumanBodyPoseObservation.JointName, minConf: Float = 0.18) -> SIMD2<Float>? {
                    guard let j = pts[name], j.confidence > minConf else { return nil }
                    return SIMD2<Float>(Float(j.location.x), Float(1.0 - j.location.y))
                }

                skeleton.neck = jointPt(.neck)
                skeleton.root = jointPt(.root)
                skeleton.leftShoulder = jointPt(.leftShoulder)
                skeleton.leftElbow = jointPt(.leftElbow)
                skeleton.leftWrist = jointPt(.leftWrist, minConf: 0.14)
                skeleton.leftHip = jointPt(.leftHip)
                skeleton.rightShoulder = jointPt(.rightShoulder)
                skeleton.rightElbow = jointPt(.rightElbow)
                skeleton.rightWrist = jointPt(.rightWrist, minConf: 0.14)
                skeleton.rightHip = jointPt(.rightHip)

                let lShoulder = pts[.leftShoulder]
                let rShoulder = pts[.rightShoulder]
                let lWrist = pts[.leftWrist]
                let rWrist = pts[.rightWrist]
                let nose = pts[.nose]

                let shoulderSpan: Float
                if let ls = lShoulder, let rs = rShoulder, ls.confidence > 0.2, rs.confidence > 0.2 {
                    shoulderSpan = max(0.08, hypotf(Float(ls.location.x - rs.location.x), Float(ls.location.y - rs.location.y)))
                    headTilt = max(-1, min(1, Float(ls.location.y - rs.location.y) * 5.0))
                    subjectCenter = SIMD2<Float>(
                        0.5 * Float(ls.location.x + rs.location.x),
                        1.0 - 0.5 * Float(ls.location.y + rs.location.y)
                    )
                } else {
                    shoulderSpan = 0.22
                }

                poseAngles = Self.computeBodyAngles(skeleton: skeleton)

                if let lw = lWrist, let rw = rWrist, lw.confidence > 0.15, rw.confidence > 0.15 {
                    let span = hypotf(Float(lw.location.x - rw.location.x), Float(lw.location.y - rw.location.y))
                    armSpread = max(0, min(1, (span / shoulderSpan - 0.6) / 2.2))
                    armHeight = max(0, min(1, 0.5 * Float(lw.location.y + rw.location.y)))

                    let wCen = SIMD2<Float>(0.5 * Float(lw.location.x + rw.location.x), 0.5 * Float(lw.location.y + rw.location.y))
                    self.lock.lock()
                    let dt = max(1.0 / 60.0, Float(timestamp - self.previousTimestamp))
                    self.previousTimestamp = timestamp
                    if let prev = self.previousWristCenter {
                        let dx = wCen.x - prev.x
                        swipeVelX = dx / dt
                        let speed = simd_length(wCen - prev) / dt
                        bodyEnergy = min(1.0, speed * 1.4)
                    }
                    self.previousWristCenter = wCen
                    self.lock.unlock()
                } else if let n = nose, n.confidence > 0.2 {
                    subjectCenter = SIMD2<Float>(Float(n.location.x), Float(1.0 - n.location.y))
                    self.lock.lock()
                    let dt = max(1.0 / 60.0, Float(timestamp - self.previousTimestamp))
                    self.previousTimestamp = timestamp
                    if let prev = self.previousWristCenter {
                        swipeVelX = (subjectCenter.x - prev.x) / dt
                        bodyEnergy = min(1.0, abs(swipeVelX) * 1.1)
                    }
                    self.previousWristCenter = subjectCenter
                    self.lock.unlock()
                }
                poseAngles.swipeVelocityX = swipeVelX
            }

            var smile: Float = 0
            var frown: Float = 0
            var mouthOpen: Float = 0
            if let face = faceReq.results?.first {
                detected = true
                if let lips = face.landmarks?.outerLips, lips.pointCount >= 6 {
                    let normPts = lips.normalizedPoints
                    var minY: CGFloat = 1, maxY: CGFloat = 0
                    var minX: CGFloat = 1, maxX: CGFloat = 0
                    var leftPt = normPts[0], rightPt = normPts[0]
                    for p in normPts {
                        minY = min(minY, p.y); maxY = max(maxY, p.y)
                        if p.x < minX { minX = p.x; leftPt = p }
                        if p.x > maxX { maxX = p.x; rightPt = p }
                    }
                    let lipW = max(0.01, Float(maxX - minX))
                    let lipH = Float(maxY - minY)
                    mouthOpen = max(0, min(1, (lipH / lipW - 0.22) / 0.55))

                    let midY = 0.5 * Float(minY + maxY)
                    let cornerAvgY = 0.5 * Float(leftPt.y + rightPt.y)
                    let curve = (cornerAvgY - midY) / lipW
                    if curve > 0.04 {
                        smile = min(1.0, (curve - 0.04) * 5.0)
                    } else if curve < -0.04 {
                        frown = min(1.0, (-curve - 0.04) * 5.0)
                    }
                }
            }

            let dist = self.sampleCenterDepth(atScreenPoint: subjectCenter, depthBuffer: depthBuffer) ?? 1.4

            self.lock.lock()
            let a: Float = 0.30
            let prev = self.state
            let s = prev.detected ? (prev.smileAmount * (1 - a) + smile * a) : smile
            let f = prev.detected ? (prev.frownAmount * (1 - a) + frown * a) : frown
            let m = prev.detected ? (prev.mouthOpenAmount * (1 - a) + mouthOpen * a) : mouthOpen
            let sp = prev.detected ? (prev.armSpread * (1 - a) + armSpread * a) : armSpread
            let ah = prev.detected ? (prev.armHeight * (1 - a) + armHeight * a) : armHeight
            let be = prev.detected ? (prev.bodyEnergy * (1 - a) + bodyEnergy * a) : bodyEnergy
            let ht = prev.detected ? (prev.headTilt * (1 - a) + headTilt * a) : headTilt

            self.state = ExpressionState(
                detected: detected,
                source: .rearPerson,
                smileAmount: s,
                frownAmount: f,
                mouthOpenAmount: m,
                browRaiseAmount: ah,
                headTilt: ht,
                distanceMeters: dist,
                armSpread: sp,
                armHeight: ah,
                bodyEnergy: max(be, sp * 0.65),
                moodLabel: detected
                    ? (poseAngles.valid ? "\(poseAngles.stance.rawValue) · \(Int(((poseAngles.leftArmToBodyDeg + poseAngles.rightArmToBodyDeg) * 0.5).rounded()))°" : Self.describeMood(smile: s, frown: f, mouth: m, brow: ah, spread: sp))
                    : "Point camera at a person",
                poseAngles: poseAngles,
                skeleton: skeleton
            )
            self.lock.unlock()
        }
    }

    // MARK: - Anatomical Angle & Stance Analysis (Testable)

    static func computeBodyAngles(skeleton s: BodySkeletonJoints) -> BodyPoseAngles {
        @inline(__always)
        func angleDegrees(_ u: SIMD2<Float>, _ v: SIMD2<Float>) -> Float {
            let lu = simd_length(u)
            let lv = simd_length(v)
            guard lu > 1e-4, lv > 1e-4 else { return 0 }
            let c = max(-1.0, min(1.0, simd_dot(u / lu, v / lv)))
            return acosf(c) * (180.0 / Float.pi)
        }

        // Portrait normalized coords have +Y pointing downward
        let defaultDown = SIMD2<Float>(0, 1)

        var valid = false
        var leftArmDeg: Float = 0
        var rightArmDeg: Float = 0
        var leftElbowDeg: Float = 180
        var rightElbowDeg: Float = 180

        if let ls = s.leftShoulder, let le = s.leftElbow {
            valid = true
            let torsoDown = (s.leftHip.map { $0 - ls }) ?? defaultDown
            leftArmDeg = angleDegrees(le - ls, torsoDown)
            if let lw = s.leftWrist {
                leftElbowDeg = angleDegrees(ls - le, lw - le)
            }
        }
        if let rs = s.rightShoulder, let re = s.rightElbow {
            valid = true
            let torsoDown = (s.rightHip.map { $0 - rs }) ?? defaultDown
            rightArmDeg = angleDegrees(re - rs, torsoDown)
            if let rw = s.rightWrist {
                rightElbowDeg = angleDegrees(rs - re, rw - re)
            }
        }

        let avgArm = 0.5 * (leftArmDeg + rightArmDeg)
        let avgElbow = 0.5 * (leftElbowDeg + rightElbowDeg)
        let minElbow = min(leftElbowDeg, rightElbowDeg)

        let stance: BodyStance
        if !valid {
            stance = .calm
        } else if leftArmDeg >= 122 && rightArmDeg >= 122 {
            stance = .skyward
        } else if leftArmDeg >= 62 && leftArmDeg <= 128 && rightArmDeg >= 62 && rightArmDeg <= 128 && avgElbow >= 125 {
            stance = .wideWings
        } else if avgArm >= 35 && minElbow <= 114 {
            stance = .conductor
        } else if abs(leftArmDeg - rightArmDeg) >= 36 {
            stance = .asymmetric
        } else {
            stance = .calm
        }

        return BodyPoseAngles(
            valid: valid,
            leftArmToBodyDeg: leftArmDeg,
            rightArmToBodyDeg: rightArmDeg,
            leftElbowBendDeg: leftElbowDeg,
            rightElbowBendDeg: rightElbowDeg,
            stance: stance,
            swipeVelocityX: 0
        )
    }

    private func sampleCenterDepth(atScreenPoint pt: SIMD2<Float>, depthBuffer: CVPixelBuffer?) -> Float? {
        guard let depthBuffer else { return nil }
        CVPixelBufferLockBaseAddress(depthBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(depthBuffer) else { return nil }
        let w = CVPixelBufferGetWidth(depthBuffer)
        let h = CVPixelBufferGetHeight(depthBuffer)
        let floatsPerRow = CVPixelBufferGetBytesPerRow(depthBuffer) / MemoryLayout<Float>.stride
        let ptr = base.assumingMemoryBound(to: Float.self)

        let cx = min(w - 1, max(0, Int(pt.y * Float(w))))
        let cy = min(h - 1, max(0, Int((1.0 - pt.x) * Float(h))))

        var vals: [Float] = []
        vals.reserveCapacity(9)
        for dy in -1...1 {
            for dx in -1...1 {
                let d = ptr[min(h - 1, max(0, cy + dy)) * floatsPerRow + min(w - 1, max(0, cx + dx))]
                if d.isFinite && d > 0.25 && d < 4.5 {
                    vals.append(d)
                }
            }
        }
        guard !vals.isEmpty else { return nil }
        vals.sort()
        return vals[vals.count / 2]
    }

    private static func describeMood(
        smile: Float,
        frown: Float,
        mouth: Float,
        brow: Float,
        spread: Float
    ) -> String {
        if smile > frown + 0.14 {
            return mouth > 0.35 ? "Joyful Chorus · Major" : "Radiant · Major"
        }
        if frown > smile + 0.14 {
            return mouth > 0.35 ? "Dramatic · Minor" : "Introspective · Minor"
        }
        if mouth > 0.40 {
            return "Vocal Filter Bloom"
        }
        if spread > 0.45 {
            return "Wide Spatial Swell"
        }
        if brow > 0.45 {
            return "Upper Shimmer"
        }
        return "Warm Harmonic Presence"
    }
}
