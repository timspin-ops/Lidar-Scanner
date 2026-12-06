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
            if options.removeFloor && cls == MeshSemanticClass.floor.rawValue { continue }
            if options.removeWalls && (cls == MeshSemanticClass.wall.rawValue || cls == MeshSemanticClass.window.rawValue || cls == MeshSemanticClass.door.rawValue) {
                continue
            }
            if options.removeCeiling && cls == MeshSemanticClass.ceiling.rawValue { continue }
            if options.removeTable && cls == MeshSemanticClass.table.rawValue { continue }

            let v0 = m.vertices[Int(tri.x)]
            let v1 = m.vertices[Int(tri.y)]
            let v2 = m.vertices[Int(tri.z)]
            let centroid = (v0 + v1 + v2) / 3.0

            if let cutY, options.removeFloor {
                // Keep triangles above the floor plane; also guard against stray flat triangles right on the plane
                let e1 = v1 - v0
                let e2 = v2 - v0
                let faceNormal = simd_normalize(simd_cross(e1, e2))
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

        // 4. Connected-component clustering to isolate the primary subject & strip floating artifacts
        var filteredMesh = ScanMesh(
            vertices: m.vertices,
            normals: m.normals,
            colors: m.colors,
            triangles: survivingTriangles,
            faceClassifications: survivingClasses,
            vertexConfidences: m.vertexConfidences,
            vertexIsHealed: m.vertexIsHealed
        ).compacted()

        if options.keepLargestComponentOnly || options.minComponentTriangles > 1 {
            filteredMesh = filterComponents(
                mesh: filteredMesh,
                keepPrimaryOnly: options.keepLargestComponentOnly,
                minTriangles: options.minComponentTriangles,
                targetAnchor: targetAnchor,
                foregroundScores: foregroundScores,
                originalVertices: m.vertices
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
        originalVertices: [SIMD3<Float>]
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
                let sizeScore = Float(comp.count)
                var anchorBonus: Float = 1.0
                if let anchor = targetAnchor {
                    let dist = simd_distance(compCenter, anchor)
                    anchorBonus = 1.0 / (0.35 + dist)
                }
                var fgBonus: Float = 1.0
                if let fg = foregroundScores, !fg.isEmpty, originalVertices.count == fg.count {
                    // Approximate using original vertex count if unchanged, else skip
                    if mesh.vertices.count == fg.count {
                        var sum: Float = 0
                        for t in comp {
                            sum += fg[Int(mesh.triangles[t].x)]
                        }
                        fgBonus = 0.5 + (sum / Float(comp.count))
                    }
                }
                return (comp, sizeScore * anchorBonus * fgBonus)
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
