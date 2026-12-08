import Foundation
import simd

/// Pure, unit-testable LiDAR depth & ARKit plane geometry analyzer for real-time dimensions,
/// doorways, stairs, surface slopes, corner angles, and 3D laser-pin polygon areas.
enum LiveMeasurementAnalyzer {

    // MARK: - Portrait Depth Unprojection (ARKit Camera Space)

    /// Unprojects a normalized portrait depth grid pixel `(gx, gy)` into world space.
    /// `(fx, fy, cx, cy)` are normalized to `[0, 1]` over the raw landscape-right sensor image,
    /// OR pass pixel intrinsics divided by `imageWidth` / `imageHeight`.
    static func unprojectDepthPixel(
        gx: Int,
        gy: Int,
        width: Int,
        height: Int,
        depthMeters: Float,
        fxNorm: Float,
        fyNorm: Float,
        cxNorm: Float,
        cyNorm: Float,
        cameraTransform: simd_float4x4
    ) -> SIMD3<Float> {
        let nx = (Float(gx) + 0.5) / Float(max(1, width))
        let ny = (Float(gy) + 0.5) / Float(max(1, height))

        // Portrait (nx, ny) -> landscape-right sensor normalized (u = ny, v = 1 - nx)
        let u = ny
        let v = 1.0 - nx

        // ARKit camera space: +X right of landscape (down in portrait), +Y up in landscape (right in portrait), -Z forward
        let xCam = (u - cxNorm) * depthMeters / max(1e-4, fxNorm)
        let yCam = -(v - cyNorm) * depthMeters / max(1e-4, fyNorm)
        let zCam = -depthMeters

        let w4 = cameraTransform * SIMD4<Float>(xCam, yCam, zCam, 1.0)
        return SIMD3<Float>(w4.x, w4.y, w4.z)
    }

    // MARK: - Live Doorway Opening & Surface Bounds Detection

    static func analyzeCrosshairDepth(
        depths: [Float],
        width: Int,
        height: Int,
        fxNorm: Float = 0.78,
        fyNorm: Float = 1.04,
        cxNorm: Float = 0.5,
        cyNorm: Float = 0.5,
        cameraTransform: simd_float4x4 = matrix_identity_float4x4
    ) -> LiveTargetMeasurement? {
        guard width >= 8, height >= 8, depths.count >= width * height else { return nil }

        let midX = width / 2
        let midY = height / 2

        @inline(__always)
        func depthAt(_ x: Int, _ y: Int) -> Float {
            guard x >= 0, x < width, y >= 0, y < height else { return 0 }
            let d = depths[y * width + x]
            return (d.isFinite && d > 0.14 && d < 6.0) ? d : 0
        }

        // Median 3x3 depth at crosshair
        var centerSamples: [Float] = []
        centerSamples.reserveCapacity(9)
        for dy in -1...1 {
            for dx in -1...1 {
                let d = depthAt(midX + dx, midY + dy)
                if d > 0 { centerSamples.append(d) }
            }
        }
        guard !centerSamples.isEmpty else { return nil }
        centerSamples.sort()
        let zCenter = centerSamples[centerSamples.count / 2]

        // 1. Check for a DOORWAY OPENING:
        // Crosshair points into deeper room space while both LEFT and RIGHT sides hit closer wall/jamb edges.
        if let doorway = detectDoorwayOpening(
            depths: depths,
            width: width,
            height: height,
            zCenter: zCenter,
            fxNorm: fxNorm,
            fyNorm: fyNorm,
            cxNorm: cxNorm,
            cyNorm: cyNorm,
            cameraTransform: cameraTransform
        ) {
            return doorway
        }

        // 2. Otherwise measure the SOLID SURFACE / OBJECT under the crosshair by walking continuous depth edges
        let jumpTol = max(0.065, zCenter * 0.055)

        var leftCol = midX
        var prevD = zCenter
        for x in stride(from: midX - 1, through: 0, by: -1) {
            let d = depthAt(x, midY)
            if d == 0 || abs(d - prevD) > jumpTol { break }
            leftCol = x
            prevD = d
        }

        var rightCol = midX
        prevD = zCenter
        for x in (midX + 1)..<width {
            let d = depthAt(x, midY)
            if d == 0 || abs(d - prevD) > jumpTol { break }
            rightCol = x
            prevD = d
        }

        var topRow = midY
        prevD = zCenter
        for y in stride(from: midY - 1, through: 0, by: -1) {
            let d = depthAt(midX, y)
            if d == 0 || abs(d - prevD) > jumpTol { break }
            topRow = y
            prevD = d
        }

        var bottomRow = midY
        prevD = zCenter
        for y in (midY + 1)..<height {
            let d = depthAt(midX, y)
            if d == 0 || abs(d - prevD) > jumpTol { break }
            bottomRow = y
            prevD = d
        }

        let leftWorld = unprojectDepthPixel(gx: leftCol, gy: midY, width: width, height: height, depthMeters: depthAt(leftCol, midY) > 0 ? depthAt(leftCol, midY) : zCenter, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let rightWorld = unprojectDepthPixel(gx: rightCol, gy: midY, width: width, height: height, depthMeters: depthAt(rightCol, midY) > 0 ? depthAt(rightCol, midY) : zCenter, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let topWorld = unprojectDepthPixel(gx: midX, gy: topRow, width: width, height: height, depthMeters: depthAt(midX, topRow) > 0 ? depthAt(midX, topRow) : zCenter, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let bottomWorld = unprojectDepthPixel(gx: midX, gy: bottomRow, width: width, height: height, depthMeters: depthAt(midX, bottomRow) > 0 ? depthAt(midX, bottomRow) : zCenter, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)

        let spanW = simd_length(rightWorld - leftWorld)
        let spanH = simd_length(topWorld - bottomWorld)
        guard spanW >= 0.04, spanH >= 0.04 else { return nil }

        // Local surface normal -> surface tilt angle (0 deg = flat horizontal floor/table, 90 deg = vertical wall)
        let pC = unprojectDepthPixel(gx: midX, gy: midY, width: width, height: height, depthMeters: zCenter, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let dR = depthAt(min(width - 1, midX + 2), midY) > 0 ? depthAt(min(width - 1, midX + 2), midY) : zCenter
        let dU = depthAt(midX, max(0, midY - 2)) > 0 ? depthAt(midX, max(0, midY - 2)) : zCenter
        let pR = unprojectDepthPixel(gx: min(width - 1, midX + 2), gy: midY, width: width, height: height, depthMeters: dR, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let pU = unprojectDepthPixel(gx: midX, gy: max(0, midY - 2), width: width, height: height, depthMeters: dU, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let normalVec = simd_cross(pR - pC, pU - pC)
        let surfaceAngleDeg: Float
        if simd_length_squared(normalVec) > 1e-8 {
            let n = simd_normalize(normalVec)
            surfaceAngleDeg = acosf(min(1.0, abs(n.y))) * (180.0 / Float.pi)
        } else {
            surfaceAngleDeg = 90.0
        }

        let kind: LiveTargetKind
        if surfaceAngleDeg < 20.0 {
            kind = .table
        } else if spanW < 0.75 && spanH < 0.75 {
            kind = .object
        } else {
            kind = .wall
        }

        let nxL = (Float(leftCol) + 0.5) / Float(width)
        let nxR = (Float(rightCol) + 0.5) / Float(width)
        let nyT = (Float(topRow) + 0.5) / Float(height)
        let nyB = (Float(bottomRow) + 0.5) / Float(height)

        let tl = unprojectDepthPixel(gx: leftCol, gy: topRow, width: width, height: height, depthMeters: zCenter, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let tr = unprojectDepthPixel(gx: rightCol, gy: topRow, width: width, height: height, depthMeters: zCenter, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let br = unprojectDepthPixel(gx: rightCol, gy: bottomRow, width: width, height: height, depthMeters: zCenter, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let bl = unprojectDepthPixel(gx: leftCol, gy: bottomRow, width: width, height: height, depthMeters: zCenter, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let cornersWorld = [tl, tr, br, bl]
        let metrics = computeQuadMetrics(cornersWorld)

        return LiveTargetMeasurement(
            kind: kind,
            label: kind == .object ? "Target Object" : (kind == .table ? "Flat Surface" : "Measured Surface"),
            widthMeters: spanW,
            heightMeters: spanH,
            thicknessMeters: nil,
            areaSqMeters: spanW * spanH,
            distanceMeters: zCenter,
            surfaceAngleDeg: surfaceAngleDeg,
            confidence: 0.75,
            cornerAnglesDeg: metrics.cornerAngles,
            edgeLengthsMeters: metrics.edgeLengths,
            cornerScreenPoints: [
                SIMD2<Float>(nxL, nyT),
                SIMD2<Float>(nxR, nyT),
                SIMD2<Float>(nxR, nyB),
                SIMD2<Float>(nxL, nyB)
            ],
            worldCenter: pC,
            worldCorners: cornersWorld
        )
    }

    static func computeQuadMetrics(_ corners: [SIMD3<Float>]) -> (edgeLengths: [Float], cornerAngles: [Float]) {
        guard corners.count == 4 else {
            return ([], [90, 90, 90, 90])
        }
        var edges: [Float] = []
        edges.reserveCapacity(4)
        var angles: [Float] = []
        angles.reserveCapacity(4)
        for i in 0..<4 {
            let prev = corners[(i + 3) % 4]
            let cur = corners[i]
            let next = corners[(i + 1) % 4]
            edges.append(simd_length(next - cur))
            let u = prev - cur
            let v = next - cur
            let lu = simd_length(u)
            let lv = simd_length(v)
            if lu > 1e-4 && lv > 1e-4 {
                let c = max(-1.0, min(1.0, simd_dot(u / lu, v / lv)))
                angles.append(acosf(c) * (180.0 / Float.pi))
            } else {
                angles.append(90.0)
            }
        }
        return (edges, angles)
    }

    private static func detectDoorwayOpening(
        depths: [Float],
        width: Int,
        height: Int,
        zCenter: Float,
        fxNorm: Float,
        fyNorm: Float,
        cxNorm: Float,
        cyNorm: Float,
        cameraTransform: simd_float4x4
    ) -> LiveTargetMeasurement? {
        let midX = width / 2
        let midY = height / 2
        let jambThreshold = zCenter - 0.30
        guard jambThreshold > 0.25 else { return nil }

        // Average across 3 middle rows for clean horizontal scan
        @inline(__always)
        func rowAvgDepth(_ x: Int, centerRow: Int) -> Float {
            var sum: Float = 0
            var c = 0
            for dy in -1...1 {
                let y = min(height - 1, max(0, centerRow + dy))
                let d = depths[y * width + x]
                if d.isFinite && d > 0.14 && d < 6.0 {
                    sum += d
                    c += 1
                }
            }
            return c > 0 ? sum / Float(c) : 0
        }

        var leftJambX: Int?
        var leftJambZ: Float = 0
        for x in stride(from: midX - 1, through: 0, by: -1) {
            let d = rowAvgDepth(x, centerRow: midY)
            if d > 0 && d < jambThreshold {
                leftJambX = x
                leftJambZ = d
                break
            }
        }

        var rightJambX: Int?
        var rightJambZ: Float = 0
        for x in (midX + 1)..<width {
            let d = rowAvgDepth(x, centerRow: midY)
            if d > 0 && d < jambThreshold {
                rightJambX = x
                rightJambZ = d
                break
            }
        }

        guard let lCol = leftJambX, let rCol = rightJambX, (rCol - lCol) >= 4 else {
            return nil
        }

        let avgJambDist = 0.5 * (leftJambZ + rightJambZ)
        let lWorld = unprojectDepthPixel(gx: lCol, gy: midY, width: width, height: height, depthMeters: leftJambZ, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let rWorld = unprojectDepthPixel(gx: rCol, gy: midY, width: width, height: height, depthMeters: rightJambZ, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let clearWidth = simd_length(rWorld - lWorld)

        // Realistic doorway / portal opening width check: 0.45 m ... 2.40 m
        guard clearWidth >= 0.45 && clearWidth <= 2.40 else { return nil }

        // Average across 3 columns for clean vertical header / floor scan (no vertical boundary smearing)
        @inline(__always)
        func colAvgDepth(centerCol: Int, y: Int) -> Float {
            var sum: Float = 0
            var c = 0
            for dx in -1...1 {
                let x = min(width - 1, max(0, centerCol + dx))
                let d = depths[y * width + x]
                if d.isFinite && d > 0.14 && d < 6.0 {
                    sum += d
                    c += 1
                }
            }
            return c > 0 ? sum / Float(c) : 0
        }

        // Look vertically for closer top lintel / header above the opening
        var topHeaderY: Int?
        for y in stride(from: midY - 1, through: 0, by: -1) {
            let d = colAvgDepth(centerCol: midX, y: y)
            if d > 0 && d < zCenter - 0.25 {
                topHeaderY = y
                break
            }
        }

        // Look downward for sill / floor discontinuity below
        var floorY: Int?
        for y in (midY + 1)..<height {
            let d = colAvgDepth(centerCol: midX, y: y)
            if d > 0 && abs(d - avgJambDist) < 0.35 && y > midY + 4 {
                floorY = y
                break
            }
        }

        let resolvedTopRow = topHeaderY ?? max(0, midY - height / 3)
        let resolvedBotRow = floorY ?? min(height - 1, midY + height / 3)

        // Unproject both top & bottom in the plane of the doorway jambs (avgJambDist) for true vertical height
        let topWorld = unprojectDepthPixel(gx: midX, gy: resolvedTopRow, width: width, height: height, depthMeters: avgJambDist, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let botWorld = unprojectDepthPixel(gx: midX, gy: resolvedBotRow, width: width, height: height, depthMeters: avgJambDist, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let measuredHeight = simd_length(topWorld - botWorld)
        let clearHeight = (topHeaderY != nil && floorY != nil)
            ? max(1.4, min(2.8, measuredHeight))
            : max(1.85, measuredHeight)

        // Estimate door frame jamb thickness by comparing reveal depth just inside jamb vs outer wall casing
        func jambRevealThickness(edgeCol: Int, stepOutward: Int, jambDepth: Float) -> Float? {
            var minWallZ: Float = jambDepth
            var maxInnerZ: Float = jambDepth
            for offset in 1...4 {
                let col = edgeCol + stepOutward * offset
                guard col >= 0 && col < width else { continue }
                let d = rowAvgDepth(col, centerRow: midY)
                if d > 0.2 {
                    minWallZ = min(minWallZ, d)
                    if d < zCenter - 0.15 {
                        maxInnerZ = max(maxInnerZ, d)
                    }
                }
            }
            let diff = max(jambDepth - minWallZ, maxInnerZ - jambDepth)
            return (diff >= 0.04 && diff <= 0.45) ? diff : nil
        }
        let leftThick = jambRevealThickness(edgeCol: lCol, stepOutward: -1, jambDepth: leftJambZ)
        let rightThick = jambRevealThickness(edgeCol: rCol, stepOutward: 1, jambDepth: rightJambZ)
        let measuredThickness: Float? = {
            if let l = leftThick, let r = rightThick { return max(l, r) }
            return leftThick ?? rightThick
        }()

        let nxL = (Float(lCol) + 0.5) / Float(width)
        let nxR = (Float(rCol) + 0.5) / Float(width)
        let nyT = (Float(resolvedTopRow) + 0.5) / Float(height)
        let nyB = (Float(resolvedBotRow) + 0.5) / Float(height)

        let tl = unprojectDepthPixel(gx: lCol, gy: resolvedTopRow, width: width, height: height, depthMeters: avgJambDist, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let tr = unprojectDepthPixel(gx: rCol, gy: resolvedTopRow, width: width, height: height, depthMeters: avgJambDist, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let br = unprojectDepthPixel(gx: rCol, gy: resolvedBotRow, width: width, height: height, depthMeters: avgJambDist, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let bl = unprojectDepthPixel(gx: lCol, gy: resolvedBotRow, width: width, height: height, depthMeters: avgJambDist, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm, cameraTransform: cameraTransform)
        let cornersWorld = [tl, tr, br, bl]
        let quadMetrics = computeQuadMetrics(cornersWorld)

        return LiveTargetMeasurement(
            kind: .doorway,
            label: "Doorway Opening",
            widthMeters: clearWidth,
            heightMeters: clearHeight,
            thicknessMeters: measuredThickness,
            areaSqMeters: clearWidth * clearHeight,
            distanceMeters: avgJambDist,
            surfaceAngleDeg: 90.0,
            confidence: (topHeaderY != nil) ? 0.92 : 0.78,
            cornerAnglesDeg: quadMetrics.cornerAngles,
            edgeLengthsMeters: quadMetrics.edgeLengths,
            cornerScreenPoints: [
                SIMD2<Float>(nxL, nyT),
                SIMD2<Float>(nxR, nyT),
                SIMD2<Float>(nxR, nyB),
                SIMD2<Float>(nxL, nyB)
            ],
            worldCenter: 0.5 * (lWorld + rWorld),
            worldCorners: cornersWorld
        )
    }

    // MARK: - Staircase Detector (ARKit Planes + Center LiDAR Column Fallback)

    static func detectStairsFromPlanes(
        _ planes: [MeasuredPlaneInput],
        cameraTransform: simd_float4x4
    ) -> StairMeasurement? {
        let camPos = SIMD3<Float>(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
        let camForward = -SIMD3<Float>(cameraTransform.columns.2.x, cameraTransform.columns.2.y, cameraTransform.columns.2.z)

        // Filter horizontal treads in front of the camera within 5.5 m
        var candidates: [(center: SIMD3<Float>, extent: SIMD2<Float>)] = []
        for p in planes {
            guard abs(p.normal.y) > 0.85 else { continue }
            let toPlane = p.center - camPos
            let dist = simd_length(toPlane)
            guard dist > 0.25 && dist < 5.5 else { continue }
            let forwardDot = simd_dot(toPlane / dist, camForward)
            guard forwardDot > 0.15 else { continue }
            candidates.append((p.center, p.extent))
        }

        guard candidates.count >= 3 else { return nil }
        candidates.sort { $0.center.y < $1.center.y }

        var risers: [Float] = []
        var treads: [Float] = []
        var widths: [Float] = []
        var runCount = 1

        for i in 1..<candidates.count {
            let dy = candidates[i].center.y - candidates[i - 1].center.y
            let horizDist = hypotf(
                candidates[i].center.x - candidates[i - 1].center.x,
                candidates[i].center.z - candidates[i - 1].center.z
            )

            if dy >= 0.10 && dy <= 0.26 && horizDist >= 0.14 && horizDist <= 0.55 {
                risers.append(dy)
                treads.append(horizDist)
                widths.append(max(candidates[i].extent.x, candidates[i].extent.y))
                runCount += 1
            }
        }

        guard risers.count >= 2 else { return nil }

        let avgRiser = risers.reduce(0, +) / Float(risers.count)
        let avgTread = treads.reduce(0, +) / Float(treads.count)
        let totalRise = risers.reduce(0, +)
        let totalRun = treads.reduce(0, +)
        let slopeDeg = atan2f(avgRiser, max(0.05, avgTread)) * (180.0 / Float.pi)
        let avgWidth = widths.isEmpty ? nil : (widths.reduce(0, +) / Float(widths.count))

        return StairMeasurement(
            stepCount: runCount,
            avgRiserMeters: avgRiser,
            avgTreadMeters: avgTread,
            totalRiseMeters: totalRise,
            totalRunMeters: totalRun,
            slopeAngleDeg: slopeDeg,
            widthMeters: avgWidth,
            screenPoints: []
        )
    }

    static func detectStairsFromDepthColumn(
        depths: [Float],
        width: Int,
        height: Int,
        fxNorm: Float = 0.78,
        fyNorm: Float = 1.04,
        cxNorm: Float = 0.5,
        cyNorm: Float = 0.5,
        cameraTransform: simd_float4x4
    ) -> StairMeasurement? {
        guard width >= 6, height >= 16, depths.count >= width * height else { return nil }

        let midX = width / 2
        let camPos = SIMD3<Float>(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)

        struct StepSample {
            let horizDist: Float
            let worldY: Float
        }

        var profile: [StepSample] = []
        for gy in stride(from: height - 2, through: 1, by: -1) {
            let d = depths[gy * width + midX]
            guard d.isFinite, d > 0.20, d < 5.0 else { continue }
            let wp = unprojectDepthPixel(
                gx: midX, gy: gy, width: width, height: height,
                depthMeters: d, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm,
                cameraTransform: cameraTransform
            )
            let hDist = hypotf(wp.x - camPos.x, wp.z - camPos.z)
            profile.append(StepSample(horizDist: hDist, worldY: wp.y))
        }

        guard profile.count >= 8 else { return nil }

        // Group into horizontal tread plateaus
        var plateaus: [(minH: Float, maxH: Float, meanY: Float)] = []
        var curMinH = profile[0].horizDist
        var curMaxH = profile[0].horizDist
        var curYSum = profile[0].worldY
        var curCount = 1

        for i in 1..<profile.count {
            let curMeanY = curYSum / Float(curCount)
            if abs(profile[i].worldY - curMeanY) < 0.045 {
                curMinH = min(curMinH, profile[i].horizDist)
                curMaxH = max(curMaxH, profile[i].horizDist)
                curYSum += profile[i].worldY
                curCount += 1
            } else {
                if curMaxH - curMinH >= 0.12 {
                    plateaus.append((curMinH, curMaxH, curMeanY))
                }
                curMinH = profile[i].horizDist
                curMaxH = profile[i].horizDist
                curYSum = profile[i].worldY
                curCount = 1
            }
        }
        if curMaxH - curMinH >= 0.12 {
            plateaus.append((curMinH, curMaxH, curYSum / Float(curCount)))
        }

        guard plateaus.count >= 3 else { return nil }

        var risers: [Float] = []
        var treads: [Float] = []
        for i in 1..<plateaus.count {
            let dy = plateaus[i].meanY - plateaus[i - 1].meanY
            let tread = max(plateaus[i - 1].maxH - plateaus[i - 1].minH, 0.22)
            if dy >= 0.10 && dy <= 0.26 {
                risers.append(dy)
                treads.append(tread)
            }
        }

        guard risers.count >= 2 else { return nil }
        let avgRiser = risers.reduce(0, +) / Float(risers.count)
        let avgTread = treads.reduce(0, +) / Float(treads.count)
        let totalRise = risers.reduce(0, +)
        let totalRun = treads.reduce(0, +)
        let slopeDeg = atan2f(avgRiser, max(0.05, avgTread)) * (180.0 / Float.pi)

        return StairMeasurement(
            stepCount: risers.count + 1,
            avgRiserMeters: avgRiser,
            avgTreadMeters: avgTread,
            totalRiseMeters: totalRise,
            totalRunMeters: totalRun,
            slopeAngleDeg: slopeDeg,
            widthMeters: nil,
            screenPoints: []
        )
    }

    // MARK: - Wall / Surface Corner Angle Detection

    static func detectCornerAngle(
        planes: [MeasuredPlaneInput],
        cameraTransform: simd_float4x4
    ) -> CornerAngleMeasurement? {
        guard planes.count >= 2 else { return nil }

        let camPos = SIMD3<Float>(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
        let camForward = -SIMD3<Float>(cameraTransform.columns.2.x, cameraTransform.columns.2.y, cameraTransform.columns.2.z)

        let frontPlanes = planes.filter { p in
            let v = p.center - camPos
            let d = simd_length(v)
            return d > 0.25 && d < 5.0 && simd_dot(v / d, camForward) > 0.25
        }
        guard frontPlanes.count >= 2 else { return nil }

        var bestPairScore: Float = Float.greatestFiniteMagnitude
        var bestAngle: Float?
        var bestLabel = "Corner"

        for i in 0..<frontPlanes.count {
            for j in (i + 1)..<frontPlanes.count {
                let a = frontPlanes[i]
                let b = frontPlanes[j]
                let nA = simd_normalize(a.normal)
                let nB = simd_normalize(b.normal)
                let dotVal = simd_dot(nA, nB)
                let angleRad = acosf(max(-1.0, min(1.0, abs(dotVal))))
                let deg = angleRad * (180.0 / Float.pi)

                // Ignore near-parallel planes (< 18 deg difference)
                guard deg >= 18.0 else { continue }

                let distBetweenCenters = simd_length(a.center - b.center)
                let combinedSpan = 0.5 * (max(a.extent.x, a.extent.y) + max(b.extent.x, b.extent.y)) + 0.65
                guard distBetweenCenters <= combinedSpan else { continue }

                let mid = 0.5 * (a.center + b.center)
                let viewDist = simd_length(mid - camPos)
                if viewDist < bestPairScore {
                    bestPairScore = viewDist
                    // Report interior wall/slope corner angle cleanly (e.g. orthogonal walls -> 90.0 deg)
                    bestAngle = (dotVal < 0) ? (180.0 - acosf(max(-1.0, min(1.0, dotVal))) * (180.0 / Float.pi)) : deg
                    let hasHoriz = abs(nA.y) > 0.8 || abs(nB.y) > 0.8
                    bestLabel = hasHoriz ? "Wall/Floor Angle" : "Wall Corner"
                }
            }
        }

        guard let angle = bestAngle else { return nil }
        return CornerAngleMeasurement(
            angleDegrees: angle,
            label: bestLabel,
            screenPoint: SIMD2<Float>(0.5, 0.42)
        )
    }

    // MARK: - Interactive Pinned Laser Tape, Angles & Arbitrary 3D Polygon Area

    static func computePinnedSummary(
        points: [PinnedPoint],
        closePolygon: Bool
    ) -> PinnedMeasurementSummary {
        guard !points.isEmpty else {
            return PinnedMeasurementSummary(
                segments: [],
                vertexAngles: [],
                totalLengthMeters: 0,
                polygonAreaSqMeters: nil,
                isClosedPolygon: false
            )
        }

        var segments: [PinnedSegment] = []
        var totalLen: Float = 0

        if points.count >= 2 {
            for i in 1..<points.count {
                let a = points[i - 1]
                let b = points[i]
                let delta = b.worldPosition - a.worldPosition
                let len = simd_length(delta)
                let slope = atan2f(abs(delta.y), max(1e-5, hypotf(delta.x, delta.z))) * (180.0 / Float.pi)
                segments.append(PinnedSegment(from: a, to: b, lengthMeters: len, slopeDegrees: slope))
                totalLen += len
            }

            if closePolygon && points.count >= 3 {
                let last = points[points.count - 1]
                let first = points[0]
                let delta = first.worldPosition - last.worldPosition
                let len = simd_length(delta)
                let slope = atan2f(abs(delta.y), max(1e-5, hypotf(delta.x, delta.z))) * (180.0 / Float.pi)
                segments.append(PinnedSegment(from: last, to: first, lengthMeters: len, slopeDegrees: slope))
                totalLen += len
            }
        }

        // Interior 3D vertex angles
        var angles: [PinnedVertexAngle] = []
        if points.count >= 3 {
            let count = points.count
            let maxVertex = (closePolygon ? count : count - 1)
            for idx in 1..<maxVertex {
                let prev = points[(idx - 1 + count) % count]
                let cur = points[idx]
                let next = points[(idx + 1) % count]
                let u = prev.worldPosition - cur.worldPosition
                let v = next.worldPosition - cur.worldPosition
                let lu = simd_length(u)
                let lv = simd_length(v)
                if lu > 1e-4 && lv > 1e-4 {
                    let c = max(-1.0, min(1.0, simd_dot(u / lu, v / lv)))
                    let deg = acosf(c) * (180.0 / Float.pi)
                    angles.append(PinnedVertexAngle(vertex: cur, prev: prev, next: next, angleDegrees: deg))
                }
            }
            if closePolygon {
                let prev = points[count - 1]
                let cur = points[0]
                let next = points[1]
                let u = prev.worldPosition - cur.worldPosition
                let v = next.worldPosition - cur.worldPosition
                let lu = simd_length(u)
                let lv = simd_length(v)
                if lu > 1e-4 && lv > 1e-4 {
                    let c = max(-1.0, min(1.0, simd_dot(u / lu, v / lv)))
                    let deg = acosf(c) * (180.0 / Float.pi)
                    angles.append(PinnedVertexAngle(vertex: cur, prev: prev, next: next, angleDegrees: deg))
                }
            }
        }

        // Exact 3D Newell-projected Shoelace polygon area
        var polyArea: Float? = nil
        if closePolygon && points.count >= 3 {
            var centroid = SIMD3<Float>.zero
            for p in points { centroid += p.worldPosition }
            centroid /= Float(points.count)

            var normalSum = SIMD3<Float>.zero
            for i in 0..<points.count {
                let p0 = points[i].worldPosition - centroid
                let p1 = points[(i + 1) % points.count].worldPosition - centroid
                normalSum += simd_cross(p0, p1)
            }

            let nLen = simd_length(normalSum)
            if nLen > 1e-6 {
                let normal = normalSum / nLen
                let refAxis = abs(normal.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
                let uAxis = simd_normalize(simd_cross(refAxis, normal))
                let vAxis = simd_normalize(simd_cross(normal, uAxis))

                var shoelace: Float = 0
                for i in 0..<points.count {
                    let a = points[i].worldPosition - centroid
                    let b = points[(i + 1) % points.count].worldPosition - centroid
                    let ax = simd_dot(a, uAxis)
                    let ay = simd_dot(a, vAxis)
                    let bx = simd_dot(b, uAxis)
                    let by = simd_dot(b, vAxis)
                    shoelace += (ax * by - bx * ay)
                }
                polyArea = 0.5 * abs(shoelace)
            }
        }

        return PinnedMeasurementSummary(
            segments: segments,
            vertexAngles: angles,
            totalLengthMeters: totalLen,
            polygonAreaSqMeters: polyArea,
            isClosedPolygon: closePolygon && points.count >= 3
        )
    }
}
