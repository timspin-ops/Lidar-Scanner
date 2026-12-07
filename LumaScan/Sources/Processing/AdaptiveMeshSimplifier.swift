import Foundation
import simd

struct SimplifyOptions: Equatable {
    var flattenPlanarSurfaces: Bool = true
    var flattenStrength: Float = 0.85
    var smoothMicroRipples: Bool = true
    var detailPreservation: Float = 0.85
    var targetReductionRatio: Float = 0.50
}

struct SimplifyReport: Equatable {
    let originalTriangles: Int
    let simplifiedTriangles: Int
    let flatRegionsFlattened: Int
}

/// Curvature-weighted Quadric Error Metric (QEM) mesh simplifier and planar surface flattener.
/// Flattens noisy walls/floors/tables and decimates flat regions while protecting intricate curvature details.
enum AdaptiveMeshSimplifier {
    private struct Quadric {
        // Symmetric 4x4 matrix stored in 10 upper-triangular Double elements
        var m00: Double = 0; var m01: Double = 0; var m02: Double = 0; var m03: Double = 0
        var m11: Double = 0; var m12: Double = 0; var m13: Double = 0
        var m22: Double = 0; var m23: Double = 0
        var m33: Double = 0

        static func fromPlane(a: Double, b: Double, c: Double, d: Double, weight: Double = 1.0) -> Quadric {
            Quadric(
                m00: a * a * weight, m01: a * b * weight, m02: a * c * weight, m03: a * d * weight,
                m11: b * b * weight, m12: b * c * weight, m13: b * d * weight,
                m22: c * c * weight, m23: c * d * weight,
                m33: d * d * weight
            )
        }

        static func + (lhs: Quadric, rhs: Quadric) -> Quadric {
            Quadric(
                m00: lhs.m00 + rhs.m00, m01: lhs.m01 + rhs.m01, m02: lhs.m02 + rhs.m02, m03: lhs.m03 + rhs.m03,
                m11: lhs.m11 + rhs.m11, m12: lhs.m12 + rhs.m12, m13: lhs.m13 + rhs.m13,
                m22: lhs.m22 + rhs.m22, m23: lhs.m23 + rhs.m23,
                m33: lhs.m33 + rhs.m33
            )
        }

        func evaluate(_ p: SIMD3<Double>) -> Double {
            let x = p.x, y = p.y, z = p.z
            let val = m00 * x * x + 2 * m01 * x * y + 2 * m02 * x * z + 2 * m03 * x
                + m11 * y * y + 2 * m12 * y * z + 2 * m13 * y
                + m22 * z * z + 2 * m23 * z
                + m33
            return max(0.0, val)
        }

        /// Solves upper-left 3x3 system A * p = -b; falls back to nil if nearly singular.
        func solveOptimalPoint() -> SIMD3<Double>? {
            let a00 = m00, a01 = m01, a02 = m02
            let a11 = m11, a12 = m12
            let a22 = m22

            let det = a00 * (a11 * a22 - a12 * a12)
                - a01 * (a01 * a22 - a12 * a02)
                + a02 * (a01 * a12 - a11 * a02)
            guard abs(det) > 1e-10 else { return nil }

            let invDet = 1.0 / det
            let c00 = a11 * a22 - a12 * a12
            let c01 = a02 * a12 - a01 * a22
            let c02 = a01 * a12 - a02 * a11
            let c11 = a00 * a22 - a02 * a02
            let c12 = a02 * a01 - a00 * a12
            let c22 = a00 * a11 - a01 * a01

            let bx = -m03, by = -m13, bz = -m23
            let px = (c00 * bx + c01 * by + c02 * bz) * invDet
            let py = (c01 * bx + c11 * by + c12 * bz) * invDet
            let pz = (c02 * bx + c12 * by + c22 * bz) * invDet
            let result = SIMD3<Double>(px, py, pz)
            return result.x.isFinite && result.y.isFinite && result.z.isFinite ? result : nil
        }
    }

    private struct EdgePair: Hashable {
        let a: Int
        let b: Int
        init(_ u: Int, _ v: Int) {
            if u < v { a = u; b = v } else { a = v; b = u }
        }
    }

    private struct HeapItem {
        let u: Int
        let v: Int
        let stampU: Int
        let stampV: Int
        let cost: Double
        let targetPos: SIMD3<Float>
    }

    static func cleanAndSimplify(
        _ mesh: ScanMesh,
        options: SimplifyOptions = SimplifyOptions()
    ) -> (mesh: ScanMesh, report: SimplifyReport) {
        let origTris = mesh.triangles.count
        guard origTris >= 6 else {
            return (mesh, SimplifyReport(originalTriangles: origTris, simplifiedTriangles: origTris, flatRegionsFlattened: 0))
        }

        // Weld UV-seam duplicates first so planar flood-fill and QEM never crack along texture chart edges
        var working = mesh.hasUVs ? weldCoincidentVertices(mesh, tolerance: 0.0003) : mesh
        working.ensureConsistentAttributes()
        working.recomputeVertexNormals()

        var flattenedCount = 0
        if options.flattenPlanarSurfaces && options.flattenStrength > 0.02 {
            flattenedCount = flattenPlanarRegions(&working, strength: options.flattenStrength)
        }
        if options.smoothMicroRipples {
            bilateralSmoothLowCurvature(&working, iterations: 2, detailPreservation: options.detailPreservation)
        }

        let targetTris = max(12, Int(Float(working.triangles.count) * (1.0 - simd_clamp(options.targetReductionRatio, 0.05, 0.88))))
        let maxErr = 0.0012 + (1.0 - simd_clamp(options.detailPreservation, 0, 1)) * 0.0045
        let curvatureScale = 2.5 + Double(simd_clamp(options.detailPreservation, 0, 1)) * 14.0

        var decimated = simplify(
            working,
            targetMaxTriangles: targetTris,
            maxGeometricError: maxErr,
            preserveBoundary: true,
            curvatureWeightScale: curvatureScale
        )
        decimated.recomputeVertexNormals()

        let report = SimplifyReport(
            originalTriangles: origTris,
            simplifiedTriangles: decimated.triangles.count,
            flatRegionsFlattened: flattenedCount
        )
        return (decimated, report)
    }

    static func simplify(
        _ mesh: ScanMesh,
        targetMaxTriangles: Int,
        maxGeometricError: Float = 0.0025,
        preserveBoundary: Bool = true,
        curvatureWeightScale: Double = 6.0
    ) -> ScanMesh {
        var m = mesh
        m.ensureConsistentAttributes()
        let vCount = m.vertices.count
        let tCount = m.triangles.count
        guard vCount > 4, tCount > targetMaxTriangles, targetMaxTriangles >= 4 else {
            return m
        }

        // 1. Compute face normals & edge counts for boundary detection
        var positions = m.vertices
        var colors = m.colors
        var confidences = m.vertexConfidences
        var healed = m.vertexIsHealed

        var triVerts = m.triangles.map { [Int($0.x), Int($0.y), Int($0.z)] }
        var triDeleted = Array(repeating: false, count: tCount)
        var triNormals = [SIMD3<Float>](repeating: SIMD3<Float>(0, 1, 0), count: tCount)
        var vertexFaces = [[Int]](repeating: [], count: vCount)
        var edgeCounts: [EdgePair: Int] = [:]
        edgeCounts.reserveCapacity(tCount * 2)

        for fi in 0..<tCount {
            let tv = triVerts[fi]
            let p0 = positions[tv[0]], p1 = positions[tv[1]], p2 = positions[tv[2]]
            let crossN = simd_cross(p1 - p0, p2 - p0)
            let len = simd_length(crossN)
            triNormals[fi] = len > 1e-8 ? (crossN / len) : SIMD3<Float>(0, 1, 0)
            vertexFaces[tv[0]].append(fi)
            vertexFaces[tv[1]].append(fi)
            vertexFaces[tv[2]].append(fi)
            edgeCounts[EdgePair(tv[0], tv[1]), default: 0] += 1
            edgeCounts[EdgePair(tv[1], tv[2]), default: 0] += 1
            edgeCounts[EdgePair(tv[2], tv[0]), default: 0] += 1
        }

        var isBoundaryVertex = Array(repeating: false, count: vCount)
        if preserveBoundary {
            for (edge, count) in edgeCounts where count == 1 {
                isBoundaryVertex[edge.a] = true
                isBoundaryVertex[edge.b] = true
            }
        }

        // 2. Estimate local curvature complexity (0 = flat plane, 1 = sharp corner/edge)
        var curvatureBoost = [Double](repeating: 1.0, count: vCount)
        for vi in 0..<vCount {
            let faces = vertexFaces[vi]
            guard faces.count >= 2 else { continue }
            var minDot: Float = 1.0
            let refN = triNormals[faces[0]]
            for j in 1..<faces.count {
                let d = simd_dot(refN, triNormals[faces[j]])
                if d < minDot { minDot = d }
            }
            // Normal spread 0..2 -> high weight on corners & fine sculptural details
            let spread = Double(max(0, 1.0 - minDot))
            curvatureBoost[vi] = 1.0 + curvatureWeightScale * min(1.0, spread)
        }

        // 3. Build initial per-vertex quadrics
        var quadrics = [Quadric](repeating: Quadric(), count: vCount)
        for fi in 0..<tCount {
            let tv = triVerts[fi]
            let n = triNormals[fi]
            let p = positions[tv[0]]
            let d = -Double(simd_dot(n, p))
            let baseQ = Quadric.fromPlane(a: Double(n.x), b: Double(n.y), c: Double(n.z), d: d)
            for idx in tv {
                let weighted = Quadric.fromPlane(
                    a: Double(n.x),
                    b: Double(n.y),
                    c: Double(n.z),
                    d: d,
                    weight: curvatureBoost[idx]
                )
                quadrics[idx] = quadrics[idx] + weighted
            }
            _ = baseQ
        }

        var vertStamp = Array(repeating: 0, count: vCount)
        var vertDeleted = Array(repeating: false, count: vCount)

        func evaluateEdge(_ u: Int, _ v: Int) -> HeapItem? {
            guard u != v, !vertDeleted[u], !vertDeleted[v] else { return nil }
            if preserveBoundary && (isBoundaryVertex[u] || isBoundaryVertex[v]) {
                return nil
            }
            let q = quadrics[u] + quadrics[v]
            let pU = positions[u]
            let pV = positions[v]
            let edgeLen = simd_distance(pU, pV)
            guard edgeLen > 1e-7 else { return nil }

            let mid = (pU + pV) * 0.5
            var bestPos = mid
            let midD = SIMD3<Double>(Double(mid.x), Double(mid.y), Double(mid.z))
            var bestCost = q.evaluate(midD)

            if let optD = q.solveOptimalPoint() {
                let optF = SIMD3<Float>(Float(optD.x), Float(optD.y), Float(optD.z))
                // Only accept optimal point if within 1.1x edge radius of midpoint (prevents wild spikes)
                if simd_distance(optF, mid) <= edgeLen * 1.1 {
                    let optCost = q.evaluate(optD)
                    if optCost <= bestCost {
                        bestCost = optCost
                        bestPos = optF
                    }
                }
            }

            // Also incorporate tiny edge-length regularizer so huge triangles aren't collapsed unnecessarily
            let regularizer = Double(edgeLen * edgeLen) * 1e-4
            return HeapItem(
                u: u,
                v: v,
                stampU: vertStamp[u],
                stampV: vertStamp[v],
                cost: bestCost + regularizer,
                targetPos: bestPos
            )
        }

        // 4. Push unique edges into min-heap
        var heap: [HeapItem] = []
        heap.reserveCapacity(edgeCounts.count)
        for edge in edgeCounts.keys {
            if let item = evaluateEdge(edge.a, edge.b) {
                heapPush(&heap, item)
            }
        }

        let maxErrDouble = Double(maxGeometricError * maxGeometricError) * 12.0
        var survivingTriangles = tCount

        while survivingTriangles > targetMaxTriangles, let item = heapPop(&heap) {
            if item.cost > maxErrDouble { break }
            let u = item.u, v = item.v
            guard !vertDeleted[u], !vertDeleted[v],
                  vertStamp[u] == item.stampU,
                  vertStamp[v] == item.stampV else {
                continue
            }

            let newPos = item.targetPos
            // Foldover check: ensure non-collapsed incident triangles don't flip normals
            var flips = false
            for fi in vertexFaces[u] + vertexFaces[v] {
                if triDeleted[fi] { continue }
                let tv = triVerts[fi]
                let hasU = (tv[0] == u || tv[1] == u || tv[2] == u)
                let hasV = (tv[0] == v || tv[1] == v || tv[2] == v)
                if hasU && hasV { continue } // This triangle will be removed

                let aPos = (tv[0] == u || tv[0] == v) ? newPos : positions[tv[0]]
                let bPos = (tv[1] == u || tv[1] == v) ? newPos : positions[tv[1]]
                let cPos = (tv[2] == u || tv[2] == v) ? newPos : positions[tv[2]]
                let newCross = simd_cross(bPos - aPos, cPos - aPos)
                let len = simd_length(newCross)
                if len <= 1e-9 || simd_dot(newCross / len, triNormals[fi]) < 0.25 {
                    flips = true
                    break
                }
            }
            if flips { continue }

            // Collapse v into u
            positions[u] = newPos
            colors[u] = (colors[u] + colors[v]) * 0.5
            confidences[u] = max(confidences[u], confidences[v])
            healed[u] = healed[u] && healed[v]
            quadrics[u] = quadrics[u] + quadrics[v]
            vertDeleted[v] = true
            vertStamp[u] += 1

            var newFacesForU: [Int] = []
            var seenFaces: Set<Int> = []
            var neighborVerts: Set<Int> = []

            for fi in vertexFaces[u] + vertexFaces[v] {
                if triDeleted[fi] || seenFaces.contains(fi) { continue }
                seenFaces.insert(fi)
                var tv = triVerts[fi]
                for slot in 0..<3 where tv[slot] == v {
                    tv[slot] = u
                }
                if tv[0] == tv[1] || tv[1] == tv[2] || tv[2] == tv[0] {
                    triDeleted[fi] = true
                    survivingTriangles -= 1
                } else {
                    triVerts[fi] = tv
                    let p0 = positions[tv[0]], p1 = positions[tv[1]], p2 = positions[tv[2]]
                    let cr = simd_cross(p1 - p0, p2 - p0)
                    let l = simd_length(cr)
                    triNormals[fi] = l > 1e-8 ? (cr / l) : triNormals[fi]
                    newFacesForU.append(fi)
                    for k in tv where k != u && !vertDeleted[k] {
                        neighborVerts.insert(k)
                    }
                }
            }
            vertexFaces[u] = newFacesForU
            vertexFaces[v].removeAll(keepingCapacity: false)

            for nb in neighborVerts {
                if let updated = evaluateEdge(u, nb) {
                    heapPush(&heap, updated)
                }
            }
        }

        var outTriangles: [SIMD3<UInt32>] = []
        var outClasses: [UInt8] = []
        outTriangles.reserveCapacity(survivingTriangles)
        outClasses.reserveCapacity(survivingTriangles)

        for fi in 0..<tCount where !triDeleted[fi] {
            let tv = triVerts[fi]
            outTriangles.append(SIMD3<UInt32>(UInt32(tv[0]), UInt32(tv[1]), UInt32(tv[2])))
            outClasses.append(fi < m.faceClassifications.count ? m.faceClassifications[fi] : 0)
        }

        var simplified = ScanMesh(
            vertices: positions,
            normals: [],
            colors: colors,
            triangles: outTriangles,
            faceClassifications: outClasses,
            vertexConfidences: confidences,
            vertexIsHealed: healed
        ).compacted()
        simplified.recomputeVertexNormals()
        return simplified
    }

    // MARK: - Binary Min-Heap Helpers

    private static func heapPush(_ heap: inout [HeapItem], _ item: HeapItem) {
        heap.append(item)
        var i = heap.count - 1
        while i > 0 {
            let parent = (i - 1) >> 1
            if heap[i].cost < heap[parent].cost {
                heap.swapAt(i, parent)
                i = parent
            } else {
                break
            }
        }
    }

    private static func heapPop(_ heap: inout [HeapItem]) -> HeapItem? {
        guard !heap.isEmpty else { return nil }
        if heap.count == 1 { return heap.removeLast() }
        let top = heap[0]
        heap[0] = heap.removeLast()
        var i = 0
        let n = heap.count
        while true {
            let left = (i << 1) + 1
            let right = left + 1
            var smallest = i
            if left < n && heap[left].cost < heap[smallest].cost { smallest = left }
            if right < n && heap[right].cost < heap[smallest].cost { smallest = right }
            if smallest == i { break }
            heap.swapAt(i, smallest)
            i = smallest
        }
        return top
    }

    // MARK: - Planar Surface Flattening & Bilateral Ripple Smoothing

    private static func weldCoincidentVertices(_ mesh: ScanMesh, tolerance: Float) -> ScanMesh {
        struct Key: Hashable { let x: Int32; let y: Int32; let z: Int32 }
        var map: [Key: UInt32] = [:]
        var verts: [SIMD3<Float>] = []
        var cols: [SIMD3<Float>] = []
        var confs: [Float] = []
        var healed: [Bool] = []
        var remap = Array(repeating: UInt32(0), count: mesh.vertices.count)

        for i in 0..<mesh.vertices.count {
            let p = mesh.vertices[i]
            let k = Key(
                x: Int32((p.x / tolerance).rounded()),
                y: Int32((p.y / tolerance).rounded()),
                z: Int32((p.z / tolerance).rounded())
            )
            if let existing = map[k] {
                remap[i] = existing
            } else {
                let next = UInt32(verts.count)
                map[k] = next
                remap[i] = next
                verts.append(p)
                cols.append(i < mesh.colors.count ? mesh.colors[i] : SIMD3<Float>(0.78, 0.80, 0.84))
                confs.append(i < mesh.vertexConfidences.count ? mesh.vertexConfidences[i] : 0.7)
                healed.append(i < mesh.vertexIsHealed.count ? mesh.vertexIsHealed[i] : false)
            }
        }

        var tris: [SIMD3<UInt32>] = []
        var classes: [UInt8] = []
        for (fi, tri) in mesh.triangles.enumerated() {
            let a = remap[Int(tri.x)], b = remap[Int(tri.y)], c = remap[Int(tri.z)]
            guard a != b, b != c, a != c else { continue }
            tris.append(SIMD3<UInt32>(a, b, c))
            classes.append(fi < mesh.faceClassifications.count ? mesh.faceClassifications[fi] : 0)
        }
        return ScanMesh(
            vertices: verts,
            colors: cols,
            triangles: tris,
            faceClassifications: classes,
            vertexConfidences: confs,
            vertexIsHealed: healed
        )
    }

    @discardableResult
    static func flattenPlanarRegions(_ mesh: inout ScanMesh, strength: Float) -> Int {
        let tCount = mesh.triangles.count
        let vCount = mesh.vertices.count
        guard tCount >= 18, vCount >= 12 else { return 0 }

        var faceNormals = [SIMD3<Float>](repeating: SIMD3<Float>(0, 1, 0), count: tCount)
        var faceAreas = [Float](repeating: 0, count: tCount)
        var faceCenters = [SIMD3<Float>](repeating: .zero, count: tCount)
        var edgeFaces: [EdgePair: [Int]] = [:]
        edgeFaces.reserveCapacity(tCount * 2)

        for fi in 0..<tCount {
            let tri = mesh.triangles[fi]
            let a = Int(tri.x), b = Int(tri.y), c = Int(tri.z)
            let p0 = mesh.vertices[a], p1 = mesh.vertices[b], p2 = mesh.vertices[c]
            let cr = simd_cross(p1 - p0, p2 - p0)
            let doubleArea = simd_length(cr)
            faceAreas[fi] = doubleArea * 0.5
            faceNormals[fi] = doubleArea > 1e-8 ? (cr / doubleArea) : SIMD3<Float>(0, 1, 0)
            faceCenters[fi] = (p0 + p1 + p2) / 3.0
            edgeFaces[EdgePair(a, b), default: []].append(fi)
            edgeFaces[EdgePair(b, c), default: []].append(fi)
            edgeFaces[EdgePair(c, a), default: []].append(fi)
        }

        var faceAdj = [[Int]](repeating: [], count: tCount)
        for list in edgeFaces.values where list.count >= 2 {
            for i in 0..<list.count {
                for j in (i + 1)..<list.count {
                    faceAdj[list[i]].append(list[j])
                    faceAdj[list[j]].append(list[i])
                }
            }
        }

        let cosThreshold: Float = 0.965 // ~15 deg tolerance protects curved objects from flattening
        let maxPlaneDist: Float = 0.018
        var visited = Array(repeating: false, count: tCount)
        var flatCount = 0

        // Track vertex face membership to separate patch interior vs corners/border
        var vertexTotalFaces = Array(repeating: 0, count: vCount)
        for tri in mesh.triangles {
            vertexTotalFaces[Int(tri.x)] += 1
            vertexTotalFaces[Int(tri.y)] += 1
            vertexTotalFaces[Int(tri.z)] += 1
        }

        for seed in 0..<tCount where !visited[seed] && faceAreas[seed] > 1e-7 {
            visited[seed] = true
            let seedN = faceNormals[seed]
            let seedC = faceCenters[seed]
            var queue = [seed]
            var patchFaces: [Int] = []
            var areaSum: Float = 0
            var normalWeightedSum = SIMD3<Float>.zero
            var centerWeightedSum = SIMD3<Float>.zero

            var head = 0
            while head < queue.count {
                let curr = queue[head]
                head += 1
                patchFaces.append(curr)
                let a = faceAreas[curr]
                areaSum += a
                normalWeightedSum += faceNormals[curr] * a
                centerWeightedSum += faceCenters[curr] * a

                for nb in faceAdj[curr] where !visited[nb] {
                    guard simd_dot(faceNormals[nb], seedN) >= cosThreshold else { continue }
                    let dist = abs(simd_dot(faceCenters[nb] - seedC, seedN))
                    if dist <= maxPlaneDist {
                        visited[nb] = true
                        queue.append(nb)
                    }
                }
            }

            // Require real architectural plane extent (>= 0.12 m^2) so curved mugs/faces stay untouched
            guard patchFaces.count >= 16, areaSum >= 0.12 else { continue }
            let nLen = simd_length(normalWeightedSum)
            guard nLen > 1e-6 else { continue }
            let planeN = normalWeightedSum / nLen
            let planeC = centerWeightedSum / areaSum

            var patchVertFaceCounts: [Int: Int] = [:]
            for fi in patchFaces {
                let tri = mesh.triangles[fi]
                patchVertFaceCounts[Int(tri.x), default: 0] += 1
                patchVertFaceCounts[Int(tri.y), default: 0] += 1
                patchVertFaceCounts[Int(tri.z), default: 0] += 1
            }

            // RMS planarity gate: skip any patch with real 3D curvature (e.g. cylinder/mug/face)
            var sumSqDist: Float = 0
            for vi in patchVertFaceCounts.keys {
                let d = simd_dot(mesh.vertices[vi] - planeC, planeN)
                sumSqDist += d * d
            }
            let rmsDist = sqrt(sumSqDist / Float(max(1, patchVertFaceCounts.count)))
            guard rmsDist <= 0.012 else { continue }

            let clampedStrength = simd_clamp(strength, 0, 1)
            for (vi, pFaceCount) in patchVertFaceCounts {
                let isInterior = (pFaceCount == vertexTotalFaces[vi])
                let w = isInterior ? clampedStrength : (clampedStrength * 0.35)
                let pos = mesh.vertices[vi]
                let signedDist = simd_dot(pos - planeC, planeN)
                if abs(signedDist) <= maxPlaneDist * 1.4 {
                    mesh.vertices[vi] = pos - planeN * (signedDist * w)
                }
            }
            flatCount += 1
        }
        return flatCount
    }

    @discardableResult
    static func snapArchitecturalPlanes(
        _ mesh: inout ScanMesh,
        planes: [DetectedPlane],
        strength: Float = 0.85
    ) -> Int {
        guard !mesh.isEmpty, !planes.isEmpty else { return 0 }
        mesh.ensureConsistentAttributes()
        if mesh.normals.count != mesh.vertices.count {
            mesh.recomputeVertexNormals()
        }

        let archClasses: Set<UInt8> = [
            MeshSemanticClass.wall.rawValue,
            MeshSemanticClass.floor.rawValue,
            MeshSemanticClass.ceiling.rawValue,
            MeshSemanticClass.table.rawValue,
            MeshSemanticClass.seat.rawValue,
            MeshSemanticClass.door.rawValue,
            MeshSemanticClass.window.rawValue
        ]

        let clampedStrength = simd_clamp(strength, 0, 1)
        let maxSnapDist: Float = 0.024
        var snappedPlanes = 0

        for plane in planes {
            let area = plane.extent.x * plane.extent.y
            guard archClasses.contains(plane.classification) || area >= 0.20 else { continue }
            let nLen = simd_length(plane.normal)
            guard nLen > 1e-5 else { continue }
            let planeN = plane.normal / nLen

            let t = plane.simdTransform
            let rawX = SIMD3<Float>(t.columns.0.x, t.columns.0.y, t.columns.0.z)
            let rawZ = SIMD3<Float>(t.columns.2.x, t.columns.2.y, t.columns.2.z)
            let axisX = simd_length(rawX) > 1e-5 ? simd_normalize(rawX) : SIMD3<Float>(1, 0, 0)
            let axisZ = simd_length(rawZ) > 1e-5 ? simd_normalize(rawZ) : SIMD3<Float>(0, 0, 1)
            let halfW = plane.extent.x * 0.5 + 0.15
            let halfH = plane.extent.y * 0.5 + 0.15

            var snappedVerts = 0
            for i in 0..<mesh.vertices.count {
                guard abs(simd_dot(mesh.normals[i], planeN)) >= 0.94 else { continue }
                let rel = mesh.vertices[i] - plane.center
                let signedDist = simd_dot(rel, planeN)
                guard abs(signedDist) <= maxSnapDist else { continue }
                let lx = simd_dot(rel, axisX)
                let lz = simd_dot(rel, axisZ)
                guard abs(lx) <= halfW && abs(lz) <= halfH else { continue }

                mesh.vertices[i] -= planeN * (signedDist * clampedStrength)
                snappedVerts += 1
            }
            if snappedVerts >= 8 {
                snappedPlanes += 1
            }
        }

        if snappedPlanes > 0 {
            mesh.recomputeVertexNormals()
        }
        return snappedPlanes
    }

    private static func bilateralSmoothLowCurvature(
        _ mesh: inout ScanMesh,
        iterations: Int,
        detailPreservation: Float
    ) {
        let vCount = mesh.vertices.count
        guard vCount > 0, !mesh.triangles.isEmpty else { return }

        var neighbors = [Set<UInt32>](repeating: [], count: vCount)
        for tri in mesh.triangles {
            neighbors[Int(tri.x)].insert(tri.y); neighbors[Int(tri.x)].insert(tri.z)
            neighbors[Int(tri.y)].insert(tri.x); neighbors[Int(tri.y)].insert(tri.z)
            neighbors[Int(tri.z)].insert(tri.x); neighbors[Int(tri.z)].insert(tri.y)
        }
        let adj = neighbors.map { $0.map { Int($0) } }
        let normalCosCutoff: Float = 0.72 + simd_clamp(detailPreservation, 0, 1) * 0.16

        for _ in 0..<iterations {
            var nextPos = mesh.vertices
            for vi in 0..<vCount {
                let ring = adj[vi]
                guard ring.count >= 3 else { continue }
                let n = mesh.normals[vi]
                let p = mesh.vertices[vi]

                var smoothAvg = SIMD3<Float>.zero
                var count = 0
                var sharpEdgeCount = 0
                for nb in ring {
                    if simd_dot(n, mesh.normals[nb]) >= normalCosCutoff {
                        smoothAvg += mesh.vertices[nb]
                        count += 1
                    } else {
                        sharpEdgeCount += 1
                    }
                }
                // Protect corners and high-detail edges from rounding
                guard sharpEdgeCount == 0, count >= 3 else { continue }
                smoothAvg /= Float(count)
                // Only project displacement along normal direction so features don't shrink sideways
                let normalOffset = simd_dot(smoothAvg - p, n)
                nextPos[vi] = p + n * (normalOffset * 0.40)
            }
            mesh.vertices = nextPos
            mesh.recomputeVertexNormals()
        }
    }
}
