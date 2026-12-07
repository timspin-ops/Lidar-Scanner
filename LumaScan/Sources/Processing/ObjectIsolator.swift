import CoreVideo
import Foundation
import simd
import UIKit
import Vision

struct IsolationOptions: Equatable {
    var removeFloor: Bool = true
    var removeWalls: Bool = true
    var removeCeiling: Bool = true
    var removeTable: Bool = false
    var useVisionSubjectDetection: Bool = true
    var keepLargestComponentOnly: Bool = true
    var minComponentTriangles: Int = 24
    /// Additional height offset above detected floor/support plane in meters.
    var floorOffsetMeters: Float = 0.015
    var cropBoundsMin: SIMD3<Float>? = nil
    var cropBoundsMax: SIMD3<Float>? = nil
}

struct IsolationResult {
    let mesh: ScanMesh
    let removedTriangleCount: Int
    let detectedSupportPlaneY: Float?
}

enum ObjectIsolator {
    /// Automatically removes floor/walls/ceiling/tables, runs Vision AI foreground subject voting
    /// when keyframes are available, prunes floating LiDAR islands, and applies optional 3D crop bounds.
    static func isolate(
        mesh: ScanMesh,
        options: IsolationOptions = IsolationOptions(),
        targetAnchor: SIMD3<Float>? = nil,
        keyframes: [KeyframeRecord] = [],
        keyframeImages: [UUID: CGImage] = [:]
    ) -> IsolationResult {
        var m = mesh
        m.ensureConsistentAttributes()
        guard !m.triangles.isEmpty, !m.vertices.isEmpty else {
            return IsolationResult(mesh: m, removedTriangleCount: 0, detectedSupportPlaneY: nil)
        }

        // 1. Detect dominant horizontal support plane (floor or table) via RANSAC
        let supportPlaneY = detectHorizontalSupportPlaneY(mesh: m)

        // 2. Optional Vision foreground instance mask voting across up to 6 keyframes
        let foregroundScores: [Float]? = {
            guard options.useVisionSubjectDetection, !keyframes.isEmpty, !keyframeImages.isEmpty else {
                return nil
            }
            return computeVisionForegroundScores(
                mesh: m,
                keyframes: keyframes,
                imagesByID: keyframeImages
            )
        }()

        // 3. Filter triangles by semantic class, support plane height, and crop box
        var survivingTriangles: [SIMD3<UInt32>] = []
        var survivingClasses: [UInt8] = []
        survivingTriangles.reserveCapacity(m.triangles.count)
        survivingClasses.reserveCapacity(m.triangles.count)

        let cutY = supportPlaneY.map { $0 + options.floorOffsetMeters }

        for (faceIdx, tri) in m.triangles.enumerated() {
            let cls = faceIdx < m.faceClassifications.count ? m.faceClassifications[faceIdx] : 0
            let v0 = m.vertices[Int(tri.x)]
            let v1 = m.vertices[Int(tri.y)]
            let v2 = m.vertices[Int(tri.z)]
            let centroid = (v0 + v1 + v2) / 3.0
            let e1 = v1 - v0
            let e2 = v2 - v0
            let crossN = simd_cross(e1, e2)
            let lenN = simd_length(crossN)
            let faceNormal = lenN > 1e-8 ? (crossN / lenN) : SIMD3<Float>(0, 1, 0)

            var protectAsVerticalSubject = false
            if let anchor = targetAnchor {
                let dx = centroid.x - anchor.x
                let dz = centroid.z - anchor.z
                if (dx * dx + dz * dz) <= (0.22 * 0.22) && abs(faceNormal.y) < 0.65 {
                    protectAsVerticalSubject = true
                }
            }

            if options.removeFloor && cls == MeshSemanticClass.floor.rawValue && !protectAsVerticalSubject { continue }
            if options.removeWalls && (cls == MeshSemanticClass.wall.rawValue || cls == MeshSemanticClass.window.rawValue || cls == MeshSemanticClass.door.rawValue) {
                continue
            }
            if options.removeCeiling && cls == MeshSemanticClass.ceiling.rawValue { continue }
            if options.removeTable && cls == MeshSemanticClass.table.rawValue && !protectAsVerticalSubject { continue }

            if let cutY, options.removeFloor, !protectAsVerticalSubject {
                let isHorizontal = abs(faceNormal.y) > 0.80
                if centroid.y < cutY && (isHorizontal || centroid.y < cutY - 0.015) {
                    continue
                }
            }

            if let bMin = options.cropBoundsMin, let bMax = options.cropBoundsMax {
                if centroid.x < bMin.x || centroid.y < bMin.y || centroid.z < bMin.z ||
                   centroid.x > bMax.x || centroid.y > bMax.y || centroid.z > bMax.z {
                    continue
                }
            }

            survivingTriangles.append(tri)
            survivingClasses.append(cls)
        }

        // Fallback if aggressive plane cut removed almost everything
        if survivingTriangles.isEmpty {
            return IsolationResult(mesh: m, removedTriangleCount: 0, detectedSupportPlaneY: supportPlaneY)
        }

        // 4. Compact surviving vertices while tracking original indices for Vision foreground scores
        var remap = Array(repeating: UInt32.max, count: m.vertices.count)
        var compactedVerts: [SIMD3<Float>] = []
        var compactedNorms: [SIMD3<Float>] = []
        var compactedCols: [SIMD3<Float>] = []
        var compactedUVs: [SIMD2<Float>] = []
        var compactedConf: [Float] = []
        var compactedHealed: [Bool] = []
        var survivingOrigVerts: [Int] = []
        var compactedTris: [SIMD3<UInt32>] = []
        var compactedClasses: [UInt8] = []
        let keepUVs = m.hasUVs

        func compactIndex(_ old: UInt32) -> UInt32? {
            let idx = Int(old)
            guard idx >= 0, idx < m.vertices.count else { return nil }
            if remap[idx] == UInt32.max {
                let next = UInt32(compactedVerts.count)
                remap[idx] = next
                compactedVerts.append(m.vertices[idx])
                compactedNorms.append(m.normals[idx])
                compactedCols.append(m.colors[idx])
                if keepUVs { compactedUVs.append(m.uvs[idx]) }
                compactedConf.append(m.vertexConfidences[idx])
                compactedHealed.append(m.vertexIsHealed[idx])
                survivingOrigVerts.append(idx)
            }
            return remap[idx]
        }

        for (i, tri) in survivingTriangles.enumerated() {
            guard let a = compactIndex(tri.x),
                  let b = compactIndex(tri.y),
                  let c = compactIndex(tri.z),
                  a != b, b != c, a != c else { continue }
            compactedTris.append(SIMD3<UInt32>(a, b, c))
            compactedClasses.append(survivingClasses[i])
        }

        var filteredMesh = ScanMesh(
            vertices: compactedVerts,
            normals: compactedNorms,
            colors: compactedCols,
            uvs: compactedUVs,
            triangles: compactedTris,
            faceClassifications: compactedClasses,
            vertexConfidences: compactedConf,
            vertexIsHealed: compactedHealed
        )

        if options.keepLargestComponentOnly || options.minComponentTriangles > 1 {
            filteredMesh = filterComponents(
                mesh: filteredMesh,
                keepPrimaryOnly: options.keepLargestComponentOnly,
                minTriangles: options.minComponentTriangles,
                targetAnchor: targetAnchor,
                foregroundScores: foregroundScores,
                origVertexIndices: survivingOrigVerts
            )
        }

        filteredMesh.recomputeVertexNormals()
        let removed = max(0, mesh.triangles.count - filteredMesh.triangles.count)
        return IsolationResult(
            mesh: filteredMesh,
            removedTriangleCount: removed,
            detectedSupportPlaneY: supportPlaneY
        )
    }

    /// Deterministic RANSAC-style horizontal plane detector to locate the lowest dominant floor/support plane.
    static func detectHorizontalSupportPlaneY(mesh: ScanMesh) -> Float? {
        guard mesh.vertices.count >= 12 else { return nil }
        let bounds = mesh.boundingBox()
        let height = bounds.max.y - bounds.min.y
        guard height > 0.04 else { return nil }

        // Gather candidate vertices whose normals point predominantly upward (or classified as floor)
        let vertexClasses = mesh.vertexClassifications()
        var floorTaggedY: [Float] = []
        var upwardNormalY: [Float] = []

        for i in 0..<mesh.vertices.count {
            let y = mesh.vertices[i].y
            if vertexClasses[i] == MeshSemanticClass.floor.rawValue {
                floorTaggedY.append(y)
            }
            if i < mesh.normals.count && mesh.normals[i].y > 0.85 {
                upwardNormalY.append(y)
            }
        }

        let candidates = floorTaggedY.count >= 20 ? floorTaggedY : upwardNormalY
        guard candidates.count >= 12 else { return nil }

        // Histogram bin search (1.5 cm bins) focused on the bottom 45% of the scan
        let binSize: Float = 0.015
        let maxSearchY = bounds.min.y + height * 0.45
        var bins: [Int32: (count: Int, sumY: Float)] = [:]
        for y in candidates where y <= maxSearchY {
            let bin = Int32(floor(y / binSize))
            var entry = bins[bin] ?? (0, 0)
            entry.count += 1
            entry.sumY += y
            bins[bin] = entry
        }

        guard let bestBin = bins.max(by: { $0.value.count < $1.value.count }),
              bestBin.value.count >= max(8, candidates.count / 12) else {
            return nil
        }

        let coarseY = bestBin.value.sumY / Float(bestBin.value.count)
        // Refine average within ±2cm band (RANSAC inlier consensus)
        var inlierSum: Float = 0
        var inlierCount = 0
        for y in candidates where abs(y - coarseY) <= 0.02 {
            inlierSum += y
            inlierCount += 1
        }
        return inlierCount > 0 ? (inlierSum / Float(inlierCount)) : coarseY
    }

    // MARK: - Vision Foreground Mask Voting

    private static func computeVisionForegroundScores(
        mesh: ScanMesh,
        keyframes: [KeyframeRecord],
        imagesByID: [UUID: CGImage]
    ) -> [Float]? {
        guard #available(iOS 17.0, *) else { return nil }

        // Sample up to 6 well-spaced keyframes
        let available = keyframes.filter { imagesByID[$0.id] != nil }
        guard !available.isEmpty else { return nil }
        let step = max(1, available.count / 6)
        let selected = stride(from: 0, to: available.count, by: step).prefix(6).map { available[$0] }

        var fgVotes = Array(repeating: Float(0), count: mesh.vertices.count)
        var totalObs = Array(repeating: Float(0), count: mesh.vertices.count)
        var anyMaskSucceeded = false

        for kf in selected {
            guard let cgImage = imagesByID[kf.id] else { continue }
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
            do {
                try handler.perform([request])
                guard let observation = request.results?.first,
                      !observation.allInstances.isEmpty else { continue }
                let maskBuffer = try observation.generateScaledMaskForImage(
                    forInstances: observation.allInstances,
                    from: handler
                )
                anyMaskSucceeded = true
                accumulateMaskVotes(
                    maskBuffer: maskBuffer,
                    keyframe: kf,
                    mesh: mesh,
                    fgVotes: &fgVotes,
                    totalObs: &totalObs
                )
            } catch {
                continue
            }
        }

        guard anyMaskSucceeded else { return nil }
        return (0..<mesh.vertices.count).map { i in
            totalObs[i] > 0 ? (fgVotes[i] / totalObs[i]) : 0.35
        }
    }

    private static func accumulateMaskVotes(
        maskBuffer: CVPixelBuffer,
        keyframe: KeyframeRecord,
        mesh: ScanMesh,
        fgVotes: inout [Float],
        totalObs: inout [Float]
    ) {
        CVPixelBufferLockBaseAddress(maskBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(maskBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(maskBuffer) else { return }

        let maskW = CVPixelBufferGetWidth(maskBuffer)
        let maskH = CVPixelBufferGetHeight(maskBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(maskBuffer)
        let fmt = CVPixelBufferGetPixelFormatType(maskBuffer)

        let worldToCam = keyframe.simdTransform.inverse
        let intr = keyframe.simdIntrinsics
        let scaleX = Float(maskW) / Float(max(1, keyframe.imageWidth))
        let scaleY = Float(maskH) / Float(max(1, keyframe.imageHeight))
        let fx = intr.columns.0.x * scaleX
        let fy = intr.columns.1.y * scaleY
        let cx = intr.columns.2.x * scaleX
        let cy = intr.columns.2.y * scaleY

        for vIdx in 0..<mesh.vertices.count {
            let pos = mesh.vertices[vIdx]
            let camPt = worldToCam * SIMD4<Float>(pos.x, pos.y, pos.z, 1.0)
            let depth = -camPt.z
            guard depth > 0.15 else { continue }

            let u = Int(((camPt.x / depth) * fx + cx).rounded())
            let v = Int(((-camPt.y / depth) * fy + cy).rounded())
            guard u >= 0, u < maskW, v >= 0, v < maskH else { continue }

            let maskVal: Float
            if fmt == kCVPixelFormatType_OneComponent32Float {
                let row = base.advanced(by: v * bytesPerRow).assumingMemoryBound(to: Float32.self)
                maskVal = row[u]
            } else {
                let row = base.advanced(by: v * bytesPerRow).assumingMemoryBound(to: UInt8.self)
                maskVal = Float(row[u]) / 255.0
            }

            totalObs[vIdx] += 1.0
            if maskVal > 0.45 {
                fgVotes[vIdx] += 1.0
            }
        }
    }

    // MARK: - 3D Connected Component Filtering

    private static func filterComponents(
        mesh: ScanMesh,
        keepPrimaryOnly: Bool,
        minTriangles: Int,
        targetAnchor: SIMD3<Float>?,
        foregroundScores: [Float]?,
        origVertexIndices: [Int]
    ) -> ScanMesh {
        let triCount = mesh.triangles.count
        guard triCount > 0 else { return mesh }

        // Map each vertex to incident triangles
        var vertexToTris: [[Int]] = Array(repeating: [], count: mesh.vertices.count)
        for (tIdx, tri) in mesh.triangles.enumerated() {
            vertexToTris[Int(tri.x)].append(tIdx)
            vertexToTris[Int(tri.y)].append(tIdx)
            vertexToTris[Int(tri.z)].append(tIdx)
        }

        var visited = Array(repeating: false, count: triCount)
        var components: [[Int]] = []
        var queue: [Int] = []

        for start in 0..<triCount {
            if visited[start] { continue }
            visited[start] = true
            queue.removeAll(keepingCapacity: true)
            queue.append(start)
            var head = 0
            while head < queue.count {
                let t = queue[head]
                head += 1
                let tri = mesh.triangles[t]
                for v in [Int(tri.x), Int(tri.y), Int(tri.z)] {
                    for neighbor in vertexToTris[v] where !visited[neighbor] {
                        visited[neighbor] = true
                        queue.append(neighbor)
                    }
                }
            }
            components.append(queue)
        }

        guard !components.isEmpty else { return mesh }

        // If Vision scores exist, precompute nearest score lookup via simple hash if vertices shifted
        var keptTris: [SIMD3<UInt32>] = []
        var keptClasses: [UInt8] = []

        if keepPrimaryOnly {
            let scoredComponents = components.map { comp -> (comp: [Int], score: Float) in
                guard comp.count >= min(minTriangles, triCount) else { return (comp, -1) }
                var centroidSum = SIMD3<Float>.zero
                for t in comp {
                    let tri = mesh.triangles[t]
                    centroidSum += mesh.vertices[Int(tri.x)]
                }
                let compCenter = centroidSum / Float(comp.count)

                var fgBonus: Float = 1.0
                if let fg = foregroundScores, !fg.isEmpty {
                    var sum: Float = 0
                    var hits = 0
                    for t in comp {
                        let vi = Int(mesh.triangles[t].x)
                        if vi < origVertexIndices.count {
                            let origIdx = origVertexIndices[vi]
                            if origIdx < fg.count {
                                sum += fg[origIdx]
                                hits += 1
                            }
                        }
                    }
                    if hits > 0 {
                        let fgAvg = sum / Float(hits)
                        fgBonus = 0.25 + fgAvg * 1.5
                    }
                }

                if let anchor = targetAnchor {
                    let dist = simd_distance(compCenter, anchor)
                    let anchorBonus = exp(-dist * 3.5)
                    let sizeFactor = log2(Float(comp.count) + 2.0)
                    return (comp, sizeFactor * anchorBonus * fgBonus)
                } else {
                    return (comp, Float(comp.count) * fgBonus)
                }
            }

            let best = scoredComponents.max(by: { $0.score < $1.score })?.comp ?? components[0]
            for t in best {
                keptTris.append(mesh.triangles[t])
                keptClasses.append(mesh.faceClassifications[t])
            }
        } else {
            for comp in components where comp.count >= minTriangles {
                for t in comp {
                    keptTris.append(mesh.triangles[t])
                    keptClasses.append(mesh.faceClassifications[t])
                }
            }
            if keptTris.isEmpty, let largest = components.max(by: { $0.count < $1.count }) {
                for t in largest {
                    keptTris.append(mesh.triangles[t])
                    keptClasses.append(mesh.faceClassifications[t])
                }
            }
        }

        return ScanMesh(
            vertices: mesh.vertices,
            normals: mesh.normals,
            colors: mesh.colors,
            triangles: keptTris,
            faceClassifications: keptClasses,
            vertexConfidences: mesh.vertexConfidences,
            vertexIsHealed: mesh.vertexIsHealed
        ).compacted()
    }
}
