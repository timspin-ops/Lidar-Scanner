import Foundation
import simd

/// Reconstructs raw ARKit / LiDAR plane detections into crisp, flat architectural walls
/// free of triangle mesh noise or furniture clutter for clean multi-wall gallery curation.
enum GalleryRoomBuilder {

    static func buildCustomRectangularRoom(
        name: String,
        widthMeters: Float,
        lengthMeters: Float,
        ceilingHeightMeters: Float = 2.65
    ) -> GallerySpace {
        let w = max(1.5, min(25.0, widthMeters))
        let l = max(1.5, min(25.0, lengthMeters))
        let h = max(2.0, min(6.0, ceilingHeightMeters))
        let hw = w * 0.5
        let hl = l * 0.5

        // Clockwise in XZ so `(-tz, tx)` inwardNormal2D always points inside the room
        let tl = SIMD2<Float>(-hw, -hl)
        let tr = SIMD2<Float>(hw, -hl)
        let br = SIMD2<Float>(hw, hl)
        let bl = SIMD2<Float>(-hw, hl)

        let walls = [
            GalleryWall(id: UUID(), label: "Wall A", start2D: tl, end2D: tr, heightMeters: h),
            GalleryWall(id: UUID(), label: "Wall B", start2D: tr, end2D: br, heightMeters: h),
            GalleryWall(id: UUID(), label: "Wall C", start2D: br, end2D: bl, heightMeters: h),
            GalleryWall(id: UUID(), label: "Wall D", start2D: bl, end2D: tl, heightMeters: h)
        ]

        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return GallerySpace(
            id: UUID(),
            name: cleanName.isEmpty ? "Studio Room" : cleanName,
            createdAt: Date(),
            floorY: 0,
            ceilingHeightMeters: h,
            walls: walls,
            artworks: []
        )
    }

    static func buildCleanRoom(name: String, from planes: [MeasuredPlaneInput]) -> GallerySpace {
        let floors = planes.filter { $0.normal.y > 0.75 }
        let ceilings = planes.filter { $0.normal.y < -0.75 }
        let floorY = floors.map { $0.center.y }.min() ?? 0.0

        let rawWalls = planes.filter { abs($0.normal.y) < 0.38 && max($0.extent.x, $0.extent.y) >= 0.35 }

        // Estimate clean ceiling height from detected ceiling or tallest vertical wall
        var estimatedCeilingH: Float = 2.65
        if let maxCeilY = ceilings.map({ $0.center.y }).max() {
            estimatedCeilingH = max(2.1, min(5.5, maxCeilY - floorY))
        } else if !rawWalls.isEmpty {
            let maxTopY = rawWalls.map { p -> Float in
                let axisZ = SIMD3<Float>(p.transform.columns.2.x, p.transform.columns.2.y, p.transform.columns.2.z)
                let axisX = SIMD3<Float>(p.transform.columns.0.x, p.transform.columns.0.y, p.transform.columns.0.z)
                let vertExtent = (abs(axisZ.y) >= abs(axisX.y)) ? p.extent.y : p.extent.x
                return p.center.y + vertExtent * 0.5
            }.max() ?? (floorY + 2.65)
            estimatedCeilingH = max(2.2, min(5.5, maxTopY - floorY))
        }

        guard !rawWalls.isEmpty else {
            return buildCustomRectangularRoom(
                name: name,
                widthMeters: 4.0,
                lengthMeters: 3.5,
                ceilingHeightMeters: estimatedCeilingH
            )
        }

        // Convert each raw ARKit vertical plane fragment to a 2D line segment in XZ
        struct RawSegment2D {
            var normal: SIMD2<Float>
            var tangent: SIMD2<Float>
            var offset: Float // dot(point, normal)
            var tMin: Float
            var tMax: Float
            var center2D: SIMD2<Float>
        }

        var segments: [RawSegment2D] = []
        for p in rawWalls {
            var n2 = SIMD2<Float>(p.normal.x, p.normal.z)
            let nLen = simd_length(n2)
            guard nLen > 1e-4 else { continue }
            n2 /= nLen

            let axisX = SIMD3<Float>(p.transform.columns.0.x, p.transform.columns.0.y, p.transform.columns.0.z)
            let axisZ = SIMD3<Float>(p.transform.columns.2.x, p.transform.columns.2.y, p.transform.columns.2.z)
            let horizExtent: Float = (abs(axisZ.y) >= abs(axisX.y)) ? p.extent.x : p.extent.y
            let halfL = max(0.20, horizExtent * 0.5)

            let tan2 = SIMD2<Float>(-n2.y, n2.x)
            let c2 = SIMD2<Float>(p.center.x, p.center.z)
            let tMid = simd_dot(c2, tan2)
            segments.append(
                RawSegment2D(
                    normal: n2,
                    tangent: tan2,
                    offset: simd_dot(c2, n2),
                    tMin: tMid - halfL,
                    tMax: tMid + halfL,
                    center2D: c2
                )
            )
        }

        guard !segments.isEmpty else {
            return buildCustomRectangularRoom(
                name: name,
                widthMeters: 4.0,
                lengthMeters: 3.5,
                ceilingHeightMeters: estimatedCeilingH
            )
        }

        // Cluster coplanar fragments (parallel within ~22° and within 0.30m plane offset)
        struct WallCluster {
            var normal: SIMD2<Float>
            var tangent: SIMD2<Float>
            var offsetSum: Float
            var weightSum: Float
            var tMin: Float
            var tMax: Float
        }

        var clusters: [WallCluster] = []
        for seg in segments {
            let segLen = max(0.1, seg.tMax - seg.tMin)
            var matched = false
            for idx in 0..<clusters.count {
                let nDot = abs(simd_dot(clusters[idx].normal, seg.normal))
                guard nDot > 0.92 else { continue }
                let sign: Float = simd_dot(clusters[idx].normal, seg.normal) >= 0 ? 1 : -1
                let avgOffset = clusters[idx].offsetSum / clusters[idx].weightSum
                let signedSegOffset = seg.offset * sign
                if abs(avgOffset - signedSegOffset) < 0.30 {
                    // Check along-tangent proximity so separate walls don't bridge wide gaps
                    let p0 = seg.center2D
                    let cProjT = simd_dot(p0, clusters[idx].tangent)
                    let half = segLen * 0.5
                    if (cProjT + half) >= (clusters[idx].tMin - 0.65) && (cProjT - half) <= (clusters[idx].tMax + 0.65) {
                        clusters[idx].offsetSum += signedSegOffset * segLen
                        clusters[idx].weightSum += segLen
                        clusters[idx].tMin = min(clusters[idx].tMin, cProjT - half)
                        clusters[idx].tMax = max(clusters[idx].tMax, cProjT + half)
                        matched = true
                        break
                    }
                }
            }
            if !matched {
                clusters.append(
                    WallCluster(
                        normal: seg.normal,
                        tangent: seg.tangent,
                        offsetSum: seg.offset * segLen,
                        weightSum: segLen,
                        tMin: seg.tMin,
                        tMax: seg.tMax
                    )
                )
            }
        }

        // Compute room centroid from clustered wall centers
        var clusterCenters: [SIMD2<Float>] = []
        for c in clusters where (c.tMax - c.tMin) >= 0.45 {
            let offset = c.offsetSum / c.weightSum
            let tCenter = 0.5 * (c.tMin + c.tMax)
            clusterCenters.append(c.normal * offset + c.tangent * tCenter)
        }
        guard !clusterCenters.isEmpty else {
            return buildCustomRectangularRoom(
                name: name,
                widthMeters: 4.0,
                lengthMeters: 3.5,
                ceilingHeightMeters: estimatedCeilingH
            )
        }

        let centroid = clusterCenters.reduce(.zero, +) / Float(clusterCenters.count)

        // Snap walls relative to the longest primary wall axis when within ~10° of 90°/180°
        let longestCluster = clusters.max(by: { ($0.tMax - $0.tMin) < ($1.tMax - $1.tMin) })!
        let baseAngle = atan2f(longestCluster.tangent.y, longestCluster.tangent.x)

        var builtWalls: [GalleryWall] = []
        for c in clusters where (c.tMax - c.tMin) >= 0.45 {
            let offset = c.offsetSum / c.weightSum
            let len = c.tMax - c.tMin
            let midPos = c.normal * offset + c.tangent * (0.5 * (c.tMin + c.tMax))

            let rawAng = atan2f(c.tangent.y, c.tangent.x)
            var rel = rawAng - baseAngle
            while rel <= -.pi { rel += 2 * .pi }
            while rel > .pi { rel -= 2 * .pi }

            let snappedStep = (rel / (.pi * 0.5)).rounded()
            let snappedRel = snappedStep * (.pi * 0.5)
            let useAngle = abs(rel - snappedRel) <= (10.0 * .pi / 180.0) ? (baseAngle + snappedRel) : rawAng
            var tanSnapped = SIMD2<Float>(cosf(useAngle), sinf(useAngle))

            // Orient tangent clockwise around room centroid so inwardNormal2D `(-tz, tx)` faces room interior
            let toCenter = centroid - midPos
            var candidateNormal = SIMD2<Float>(-tanSnapped.y, tanSnapped.x)
            if simd_dot(candidateNormal, toCenter) < 0 {
                tanSnapped = -tanSnapped
                candidateNormal = -candidateNormal
            }

            let start2D = midPos - tanSnapped * (len * 0.5)
            let end2D = midPos + tanSnapped * (len * 0.5)
            builtWalls.append(
                GalleryWall(
                    id: UUID(),
                    label: "Wall",
                    start2D: start2D,
                    end2D: end2D,
                    heightMeters: estimatedCeilingH
                )
            )
        }

        // Order walls clockwise around centroid & normalize center to XZ (0, 0) for easy dollhouse orbit
        builtWalls.sort { a, b in
            let angA = atan2f(a.center2D.y - centroid.y, a.center2D.x - centroid.x)
            let angB = atan2f(b.center2D.y - centroid.y, b.center2D.x - centroid.x)
            return angA < angB
        }

        let letters = ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J"]
        for i in 0..<builtWalls.count {
            builtWalls[i].start2D -= centroid
            builtWalls[i].end2D -= centroid
            let suffix = i < letters.count ? letters[i] : "\(i + 1)"
            builtWalls[i].label = "Wall \(suffix)"
        }

        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return GallerySpace(
            id: UUID(),
            name: cleanName.isEmpty ? "Scanned Gallery" : cleanName,
            createdAt: Date(),
            floorY: 0,
            ceilingHeightMeters: estimatedCeilingH,
            walls: builtWalls,
            artworks: []
        )
    }
}
