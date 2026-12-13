import Foundation
import UIKit
import simd

/// Pure geometric Vision-rectangle + LiDAR-depth wall-plane analyzer for measuring multiple wall artworks
/// simultaneously and tracking replacement art placement without drift.
enum WallArtAnalyzer {

    /// Converts top-left `[0, 1]` viewport coordinates from the active `UIInterfaceOrientation`
    /// into ARKit's sensor-fixed `.portrait` normalized space used by depth grids and `VNImageRequestHandler(..., orientation: .right)`.
    static func viewportToPortraitNormalized(_ pt: SIMD2<Float>, orientation: UIInterfaceOrientation) -> SIMD2<Float> {
        switch orientation {
        case .landscapeRight:
            return SIMD2<Float>(1.0 - pt.y, pt.x)
        case .landscapeLeft:
            return SIMD2<Float>(pt.y, 1.0 - pt.x)
        case .portraitUpsideDown:
            return SIMD2<Float>(1.0 - pt.x, 1.0 - pt.y)
        default:
            return pt
        }
    }

    // MARK: - Portrait Normalized Ray & Unprojection Math (ARKit Camera Space)

    /// Unprojects a normalized top-left-origin portrait viewport point `(nx, ny)` at `depthMeters` into world space.
    static func unprojectPortraitNormalized(
        nx: Float,
        ny: Float,
        depthMeters: Float,
        fxNorm: Float,
        fyNorm: Float,
        cxNorm: Float,
        cyNorm: Float,
        cameraTransform: simd_float4x4
    ) -> SIMD3<Float> {
        let u = ny
        let v = 1.0 - nx
        let xCam = (u - cxNorm) * depthMeters / max(1e-4, fxNorm)
        let yCam = -(v - cyNorm) * depthMeters / max(1e-4, fyNorm)
        let zCam = -depthMeters
        let w4 = cameraTransform * SIMD4<Float>(xCam, yCam, zCam, 1.0)
        return SIMD3<Float>(w4.x, w4.y, w4.z)
    }

    /// Returns a unit world-space ray direction from the camera position through portrait normalized `(nx, ny)`.
    static func rayDirectionPortraitNormalized(
        nx: Float,
        ny: Float,
        fxNorm: Float,
        fyNorm: Float,
        cxNorm: Float,
        cyNorm: Float,
        cameraTransform: simd_float4x4
    ) -> SIMD3<Float> {
        let u = ny
        let v = 1.0 - nx
        let xCam = (u - cxNorm) / max(1e-4, fxNorm)
        let yCam = -(v - cyNorm) / max(1e-4, fyNorm)
        let localDir = simd_normalize(SIMD3<Float>(xCam, yCam, -1.0))
        let w4 = cameraTransform * SIMD4<Float>(localDir.x, localDir.y, localDir.z, 0.0)
        return simd_normalize(SIMD3<Float>(w4.x, w4.y, w4.z))
    }

    static func intersectRayWithPlane(
        rayOrigin: SIMD3<Float>,
        rayDir: SIMD3<Float>,
        planePoint: SIMD3<Float>,
        planeNormal: SIMD3<Float>
    ) -> Float? {
        let denom = simd_dot(rayDir, planeNormal)
        guard abs(denom) > 1e-4 else { return nil }
        let t = simd_dot(planePoint - rayOrigin, planeNormal) / denom
        return (t.isFinite && t > 0.18 && t < 8.0) ? t : nil
    }

    // MARK: - Wall Plane Fitting (LiDAR Depth + ARPlaneAnchor + Non-LiDAR Visual Feature Fusion)

    static func fitWallPlane(
        depths: [Float],
        width: Int,
        height: Int,
        rectCornersNorm: [SIMD2<Float>],
        planes: [MeasuredPlaneInput],
        fxNorm: Float,
        fyNorm: Float,
        cxNorm: Float,
        cyNorm: Float,
        cameraTransform: simd_float4x4,
        featurePoints: [SIMD3<Float>] = []
    ) -> (point: SIMD3<Float>, normal: SIMD3<Float>)? {
        guard rectCornersNorm.count == 4 else { return nil }

        let xs = rectCornersNorm.map(\.x)
        let ys = rectCornersNorm.map(\.y)
        let minX = max(0.02, min(0.98, xs.min() ?? 0.2))
        let maxX = max(0.02, min(0.98, xs.max() ?? 0.8))
        let minY = max(0.02, min(0.98, ys.min() ?? 0.2))
        let maxY = max(0.02, min(0.98, ys.max() ?? 0.8))
        let cxRect = 0.5 * (minX + maxX)
        let cyRect = 0.5 * (minY + maxY)

        struct DepthSample {
            let nx: Float
            let ny: Float
            let depth: Float
            let world: SIMD3<Float>
        }

        var samples: [DepthSample] = []
        if width >= 4, height >= 4, depths.count >= width * height {
            samples.reserveCapacity(25)
            for iy in 0..<5 {
                let fracY = 0.15 + 0.70 * (Float(iy) / 4.0)
                let ny = minY + (maxY - minY) * fracY
                let gy = min(height - 1, max(0, Int((ny * Float(height)).rounded(.down))))
                for ix in 0..<5 {
                    let fracX = 0.15 + 0.70 * (Float(ix) / 4.0)
                    let nx = minX + (maxX - minX) * fracX
                    let gx = min(width - 1, max(0, Int((nx * Float(width)).rounded(.down))))
                    let d = depths[gy * width + gx]
                    guard d.isFinite && d > 0.20 && d < 6.0 else { continue }
                    let wp = unprojectPortraitNormalized(
                        nx: nx, ny: ny, depthMeters: d,
                        fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm,
                        cameraTransform: cameraTransform
                    )
                    samples.append(DepthSample(nx: nx, ny: ny, depth: d, world: wp))
                }
            }
        }

        let camPos = SIMD3<Float>(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
        let camForward = -SIMD3<Float>(cameraTransform.columns.2.x, cameraTransform.columns.2.y, cameraTransform.columns.2.z)
        let centerRay = rayDirectionPortraitNormalized(
            nx: cxRect, ny: cyRect,
            fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm,
            cameraTransform: cameraTransform
        )

        let sortedDepths = samples.map(\.depth).sorted()
        let zMedOptional: Float? = sortedDepths.isEmpty ? nil : sortedDepths[sortedDepths.count / 2]

        // 1. Prefer an ARKit vertical plane (with LiDAR depth consistency check if LiDAR samples are present,
        //    or direct vertical plane raycast on standard non-LiDAR iPhones)
        var bestPlaneHit: (score: Float, point: SIMD3<Float>, normal: SIMD3<Float>)?
        for p in planes {
            guard abs(p.normal.y) < 0.45 else { continue }
            guard let t = intersectRayWithPlane(
                rayOrigin: camPos,
                rayDir: centerRay,
                planePoint: p.center,
                planeNormal: p.normal
            ), t >= 0.35 && t <= 6.0 else { continue }

            let hitWorld = camPos + centerRay * t
            let local = p.transform.inverse * SIMD4<Float>(hitWorld.x, hitWorld.y, hitWorld.z, 1.0)
            let halfW = max(0.35, p.extent.x * 0.70)
            let halfH = max(0.35, p.extent.y * 0.70)
            guard abs(local.x) <= halfW && abs(local.z) <= halfH else { continue }

            let score: Float
            if let zMed = zMedOptional {
                let diff = abs(t - zMed)
                guard diff < 0.22 else { continue }
                score = diff
            } else {
                score = t
            }

            var n = simd_normalize(p.normal)
            if simd_dot(n, -centerRay) < 0 { n = -n }
            if bestPlaneHit == nil || score < bestPlaneHit!.score {
                bestPlaneHit = (score, hitWorld, n)
            }
        }
        if let hit = bestPlaneHit {
            return (hit.point, hit.normal)
        }

        // 2. LiDAR depth-sample plane fit
        if let zMed = zMedOptional {
            let inliers = samples.filter { abs($0.depth - zMed) < 0.16 }
            let usable = inliers.count >= 3 ? inliers : samples

            var centroid = SIMD3<Float>.zero
            for s in usable { centroid += s.world }
            centroid /= Float(usable.count)

            let leftPts = usable.filter { $0.nx < cxRect }
            let rightPts = usable.filter { $0.nx >= cxRect }
            let topPts = usable.filter { $0.ny < cyRect }
            let botPts = usable.filter { $0.ny >= cyRect }

            var fittedNormal = -camForward
            if !leftPts.isEmpty && !rightPts.isEmpty && !topPts.isEmpty && !botPts.isEmpty {
                let lMean = leftPts.reduce(SIMD3<Float>.zero) { $0 + $1.world } / Float(leftPts.count)
                let rMean = rightPts.reduce(SIMD3<Float>.zero) { $0 + $1.world } / Float(rightPts.count)
                let tMean = topPts.reduce(SIMD3<Float>.zero) { $0 + $1.world } / Float(topPts.count)
                let bMean = botPts.reduce(SIMD3<Float>.zero) { $0 + $1.world } / Float(botPts.count)

                let vH = rMean - lMean
                let vV = tMean - bMean
                let cross = simd_cross(vH, vV)
                if simd_length_squared(cross) > 1e-8 {
                    fittedNormal = simd_normalize(cross)
                    if simd_dot(fittedNormal, -centerRay) < 0 {
                        fittedNormal = -fittedNormal
                    }
                }
            }

            if abs(fittedNormal.y) > 0.80 {
                return nil
            }
            return (centroid, fittedNormal)
        }

        // 3. Non-LiDAR visual feature point cone fallback when ARPlaneAnchor isn't ready yet
        if !featurePoints.isEmpty {
            var coneDepths: [Float] = []
            for fp in featurePoints {
                let v = fp - camPos
                let dist = simd_length(v)
                guard dist > 0.35 && dist < 5.5 else { continue }
                let dir = v / dist
                let forwardProj = simd_dot(v, camForward)
                guard forwardProj > 0.35 else { continue }
                // Within ~0.16 rad cone (~9 deg) of rectangle center ray
                if simd_dot(dir, centerRay) > 0.985 {
                    coneDepths.append(dist)
                }
            }
            if coneDepths.count >= 4 {
                coneDepths.sort()
                let med = coneDepths[coneDepths.count / 2]
                var wallNorm = -camForward
                wallNorm.y = 0
                if simd_length_squared(wallNorm) > 1e-4 {
                    wallNorm = simd_normalize(wallNorm)
                } else {
                    wallNorm = -camForward
                }
                return (camPos + centerRay * med, wallNorm)
            }
        }

        return nil
    }

    // MARK: - Multi-Artwork Measurement & Nested Frame Deduplication

    static func measureVisionRectangles(
        rects: [VisionRectInput],
        depths: [Float],
        width: Int,
        height: Int,
        planes: [MeasuredPlaneInput],
        fxNorm: Float = 0.78,
        fyNorm: Float = 1.04,
        cxNorm: Float = 0.5,
        cyNorm: Float = 0.5,
        cameraTransform: simd_float4x4 = matrix_identity_float4x4,
        timestamp: TimeInterval = 0,
        minDimensionMeters: Float = 0.1016,
        dismissedCenters: [SIMD3<Float>] = [],
        featurePoints: [SIMD3<Float>] = []
    ) -> [DetectedArtwork] {
        guard !rects.isEmpty else { return [] }

        let camPos = SIMD3<Float>(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
        var rawArtworks: [DetectedArtwork] = []
        rawArtworks.reserveCapacity(rects.count)

        for rect in rects {
            let normCorners = [rect.topLeft, rect.topRight, rect.bottomRight, rect.bottomLeft]
            guard let wallPlane = fitWallPlane(
                depths: depths,
                width: width,
                height: height,
                rectCornersNorm: normCorners,
                planes: planes,
                fxNorm: fxNorm,
                fyNorm: fyNorm,
                cxNorm: cxNorm,
                cyNorm: cyNorm,
                cameraTransform: cameraTransform,
                featurePoints: featurePoints
            ) else { continue }

            // Strictly vertical walls only — prevents floors, desks, and baseboards from showing up as hanging art
            guard abs(wallPlane.normal.y) < 0.45 else { continue }

            var worldCorners: [SIMD3<Float>] = []
            worldCorners.reserveCapacity(4)
            var validAll = true
            for pt in normCorners {
                let ray = rayDirectionPortraitNormalized(
                    nx: pt.x, ny: pt.y,
                    fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: cxNorm, cyNorm: cyNorm,
                    cameraTransform: cameraTransform
                )
                guard let t = intersectRayWithPlane(
                    rayOrigin: camPos,
                    rayDir: ray,
                    planePoint: wallPlane.point,
                    planeNormal: wallPlane.normal
                ), t >= 0.25, t <= 5.5 else {
                    validAll = false
                    break
                }
                worldCorners.append(camPos + ray * t)
            }
            guard validAll, worldCorners.count == 4 else { continue }

            let wTop = simd_length(worldCorners[1] - worldCorners[0])
            let wBot = simd_length(worldCorners[2] - worldCorners[3])
            let hRight = simd_length(worldCorners[2] - worldCorners[1])
            let hLeft = simd_length(worldCorners[3] - worldCorners[0])

            let measuredW = 0.5 * (wTop + wBot)
            let measuredH = 0.5 * (hRight + hLeft)
            guard measuredW >= minDimensionMeters, measuredW <= 2.4,
                  measuredH >= minDimensionMeters, measuredH <= 2.4 else {
                continue
            }

            let aspect = min(measuredW, measuredH) / max(1e-4, max(measuredW, measuredH))
            guard aspect >= 0.25 else { continue }

            let wSym = abs(wTop - wBot) / max(0.01, max(wTop, wBot))
            let hSym = abs(hLeft - hRight) / max(0.01, max(hLeft, hRight))
            guard wSym <= 0.35 && hSym <= 0.35 else { continue }

            let center = 0.25 * (worldCorners[0] + worldCorners[1] + worldCorners[2] + worldCorners[3])
            let dist = simd_length(center - camPos)
            guard dist >= 0.25 && dist <= 5.5 else { continue }

            if dismissedCenters.contains(where: { simd_length($0 - center) < 0.16 }) {
                continue
            }

            rawArtworks.append(
                DetectedArtwork(
                    id: UUID(),
                    indexLabel: "ART",
                    worldCenter: center,
                    worldNormal: wallPlane.normal,
                    worldCorners: worldCorners,
                    screenCorners: normCorners,
                    widthMeters: measuredW,
                    heightMeters: measuredH,
                    areaSqMeters: measuredW * measuredH,
                    distanceMeters: dist,
                    confidence: rect.confidence,
                    lastSeenTimestamp: timestamp
                )
            )
        }

        // Deduplicate inner mat / rabbet rectangles inside an outer picture frame (keep the larger outer frame)
        let sortedByArea = rawArtworks.sorted { $0.areaSqMeters > $1.areaSqMeters }
        var kept: [DetectedArtwork] = []
        for candidate in sortedByArea {
            let isNestedInsideExisting = kept.contains { outer in
                let normalAlign = abs(simd_dot(candidate.worldNormal, outer.worldNormal))
                guard normalAlign > 0.85 else { return false }
                let planeOffset = abs(simd_dot(candidate.worldCenter - outer.worldCenter, outer.worldNormal))
                guard planeOffset < 0.14 else { return false }

                let inPlaneDist = simd_length(candidate.worldCenter - outer.worldCenter)
                let containmentRadius = 0.52 * max(outer.widthMeters, outer.heightMeters)
                return inPlaneDist < containmentRadius && candidate.areaSqMeters < outer.areaSqMeters * 0.90
            }
            if !isNestedInsideExisting {
                kept.append(candidate)
            }
        }

        return kept
    }

    // MARK: - Temporal Matching, Smoothing & Hold Grace

    static func reconcileDetections(
        existing: [DetectedArtwork],
        incoming: [DetectedArtwork],
        timestamp: TimeInterval,
        holdGrace: TimeInterval = 1.2,
        smoothingAlpha: Float = 0.22,
        maxAutoCount: Int? = nil
    ) -> [DetectedArtwork] {
        var result: [DetectedArtwork] = []
        var matchedIncomingIndices: Set<Int> = []

        for old in existing {
            var bestIdx: Int?
            var bestDist: Float = Float.greatestFiniteMagnitude
            let matchTol = max(0.14, 0.38 * min(old.widthMeters, old.heightMeters))

            for (idx, inc) in incoming.enumerated() where !matchedIncomingIndices.contains(idx) {
                let d = simd_length(inc.worldCenter - old.worldCenter)
                if d <= matchTol && d < bestDist {
                    bestDist = d
                    bestIdx = idx
                }
            }

            if let idx = bestIdx {
                matchedIncomingIndices.insert(idx)
                let inc = incoming[idx]
                var updated = old
                updated.lastSeenTimestamp = timestamp
                updated.confidence = inc.confidence

                // Locked / pinned / replaced artworks hold their exact 3D wall geometry rock-steady
                if !old.isLocked && !old.hasReplacementArt && !old.isPinnedByUser {
                    let a = smoothingAlpha
                    updated.worldCenter = old.worldCenter * (1 - a) + inc.worldCenter * a
                    updated.worldNormal = simd_normalize(old.worldNormal * (1 - a) + inc.worldNormal * a)
                    if old.worldCorners.count == 4 && inc.worldCorners.count == 4 {
                        updated.worldCorners = (0..<4).map { i in
                            old.worldCorners[i] * (1 - a) + inc.worldCorners[i] * a
                        }
                    } else {
                        updated.worldCorners = inc.worldCorners
                    }
                    updated.widthMeters = old.widthMeters * (1 - a) + inc.widthMeters * a
                    updated.heightMeters = old.heightMeters * (1 - a) + inc.heightMeters * a
                    updated.areaSqMeters = updated.widthMeters * updated.heightMeters
                    updated.distanceMeters = old.distanceMeters * (1 - a) + inc.distanceMeters * a
                    updated.screenCorners = inc.screenCorners
                }
                result.append(updated)
            } else if old.isLocked || old.hasReplacementArt || old.isPinnedByUser || (timestamp - old.lastSeenTimestamp) <= holdGrace {
                result.append(old)
            }
        }

        for (idx, inc) in incoming.enumerated() where !matchedIncomingIndices.contains(idx) {
            result.append(inc)
        }

        // If the user picked an explicit Art Count cap (e.g. 3), preserve pinned/replaced/locked
        // pieces first, then keep the largest remaining auto-detected artworks so clutter falls away.
        if let cap = maxAutoCount, cap >= 1 {
            let preserved = result.filter { $0.isLocked || $0.hasReplacementArt || $0.isPinnedByUser }
            let autoDetected = result
                .filter { !$0.isLocked && !$0.hasReplacementArt && !$0.isPinnedByUser }
                .sorted { $0.areaSqMeters > $1.areaSqMeters }
            let remainingSlots = max(0, cap - preserved.count)
            result = preserved + Array(autoDetected.prefix(remainingSlots))
        }

        // Order consistently left-to-right on screen and assign ART 1, ART 2, ... labels
        result.sort { lhs, rhs in
            let lx = lhs.screenCorners.isEmpty ? lhs.worldCenter.x : (lhs.screenCorners.map(\.x).reduce(0, +) / Float(lhs.screenCorners.count))
            let rx = rhs.screenCorners.isEmpty ? rhs.worldCenter.x : (rhs.screenCorners.map(\.x).reduce(0, +) / Float(rhs.screenCorners.count))
            return lx < rx
        }
        for i in 0..<result.count {
            result[i].indexLabel = "ART \(i + 1)"
        }
        return result
    }

    // MARK: - Adjacent Artwork Spacing Readouts

    static func computeNeighborGaps(artworks: [DetectedArtwork]) -> [ArtworkGapMeasurement] {
        let valid = artworks.filter { $0.screenCorners.count == 4 }
        guard valid.count >= 2 else { return [] }

        let ordered = valid.sorted { lhs, rhs in
            let lx = lhs.screenCorners.map(\.x).reduce(0, +) / 4.0
            let rx = rhs.screenCorners.map(\.x).reduce(0, +) / 4.0
            return lx < rx
        }

        var gaps: [ArtworkGapMeasurement] = []
        for i in 0..<(ordered.count - 1) {
            let a = ordered[i]
            let b = ordered[i + 1]

            // Same wall check
            let nA = simd_normalize(a.worldNormal)
            let nB = simd_normalize(b.worldNormal)
            guard abs(simd_dot(nA, nB)) > 0.85 else { continue }
            let alignedNB = simd_dot(nA, nB) >= 0 ? nB : -nB
            let avgN = simd_normalize(nA + alignedNB)
            let planeOffset = abs(simd_dot(b.worldCenter - a.worldCenter, avgN))
            guard planeOffset < 0.18 else { continue }

            // Check screen vertical overlap and non-overlapping horizontal order
            let aMinY = a.screenCorners.map(\.y).min() ?? 0
            let aMaxY = a.screenCorners.map(\.y).max() ?? 0
            let bMinY = b.screenCorners.map(\.y).min() ?? 0
            let bMaxY = b.screenCorners.map(\.y).max() ?? 0
            guard min(aMaxY, bMaxY) > max(aMinY, bMinY) else { continue }

            let aRightX = 0.5 * (a.screenCorners[1].x + a.screenCorners[2].x)
            let aRightY = 0.5 * (a.screenCorners[1].y + a.screenCorners[2].y)
            let bLeftX = 0.5 * (b.screenCorners[0].x + b.screenCorners[3].x)
            let bLeftY = 0.5 * (b.screenCorners[0].y + b.screenCorners[3].y)
            guard bLeftX > aRightX + 0.015 else { continue }

            // Horizontal in-plane distance between centers minus half-widths.
            // Derive the wall's horizontal axis from the artworks' own top/bottom edges
            // (falls back to worldUp × avgN if worldCorners are absent).
            var horizAxis = SIMD3<Float>.zero
            if a.worldCorners.count == 4 {
                horizAxis += (a.worldCorners[1] - a.worldCorners[0]) + (a.worldCorners[2] - a.worldCorners[3])
            }
            if b.worldCorners.count == 4 {
                horizAxis += (b.worldCorners[1] - b.worldCorners[0]) + (b.worldCorners[2] - b.worldCorners[3])
            }
            horizAxis -= avgN * simd_dot(horizAxis, avgN)
            if simd_length_squared(horizAxis) < 1e-6 {
                let worldUp = SIMD3<Float>(0, 1, 0)
                horizAxis = simd_cross(worldUp, avgN)
                if simd_length_squared(horizAxis) < 1e-6 {
                    horizAxis = SIMD3<Float>(1, 0, 0)
                }
            }
            horizAxis = simd_normalize(horizAxis)
            let centerHorizDist = abs(simd_dot(b.worldCenter - a.worldCenter, horizAxis))
            let gapM = centerHorizDist - (a.displayWidthMeters + b.displayWidthMeters) * 0.5
            guard gapM >= 0.02 && gapM <= 1.50 else { continue }

            let startS = SIMD2<Float>(aRightX, aRightY)
            let endS = SIMD2<Float>(bLeftX, bLeftY)
            let midS = (startS + endS) * 0.5
            gaps.append(
                ArtworkGapMeasurement(
                    id: "\(a.id.uuidString)-\(b.id.uuidString)",
                    gapMeters: gapM,
                    startScreen: startS,
                    endScreen: endS,
                    midScreen: midS
                )
            )
        }
        return gaps
    }

    // MARK: - 2D Hit Testing

    static func pointInQuad(_ point: SIMD2<Float>, quad: [SIMD2<Float>]) -> Bool {
        guard quad.count == 4 else { return false }
        var hasPos = false
        var hasNeg = false
        for i in 0..<4 {
            let a = quad[i]
            let b = quad[(i + 1) % 4]
            let cross = (b.x - a.x) * (point.y - a.y) - (b.y - a.y) * (point.x - a.x)
            if cross > 1e-6 { hasPos = true }
            if cross < -1e-6 { hasNeg = true }
            if hasPos && hasNeg { return false }
        }
        return hasPos || hasNeg
    }
}
