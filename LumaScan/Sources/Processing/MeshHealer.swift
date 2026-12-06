import Foundation
import simd

struct HealingReport: Equatable {
    let holesFound: Int
    let holesFilled: Int
    let addedTriangles: Int
    let remainingBoundaryEdges: Int
}

enum MeshHealer {
    private struct DirectedEdge: Hashable {
        let from: UInt32
        let to: UInt32
    }

    private struct UndirectedEdge: Hashable {
        let a: UInt32
        let b: UInt32
        init(_ u: UInt32, _ v: UInt32) {
            if u < v { a = u; b = v } else { a = v; b = u }
        }
    }

    /// Detects open boundary edge loops caused by floor/wall/background cuts or sparse angles,
    /// caps planar cuts and ear-clips/fairs organic holes, and inpaints vertex colors from seams.
    static func healCutsAndHoles(
        mesh: ScanMesh,
        maxLoopEdgeCount: Int = 600,
        smoothingIterations: Int = 3
    ) -> (mesh: ScanMesh, report: HealingReport) {
        var working = mesh
        working.ensureConsistentAttributes()
        guard !working.triangles.isEmpty else {
            return (working, HealingReport(holesFound: 0, holesFilled: 0, addedTriangles: 0, remainingBoundaryEdges: 0))
        }

        let loops = findBoundaryLoops(triangles: working.triangles)
        guard !loops.isEmpty else {
            return (working, HealingReport(holesFound: 0, holesFilled: 0, addedTriangles: 0, remainingBoundaryEdges: 0))
        }

        var newlyAddedVertices: Set<UInt32> = []
        var lockedBoundaryVertices: Set<UInt32> = []
        var holesFilled = 0
        var totalAddedTris = 0

        for loop in loops {
            guard loop.count >= 3, loop.count <= maxLoopEdgeCount else { continue }
            for v in loop { lockedBoundaryVertices.insert(v) }

            let result = fillLoop(loop, into: &working)
            if result.addedTriangles > 0 {
                holesFilled += 1
                totalAddedTris += result.addedTriangles
                for v in result.newVertices { newlyAddedVertices.insert(v) }
            }
        }

        // Smooth interior patch vertices (locked boundary preserves sharp cut perimeter fit)
        if !newlyAddedVertices.isEmpty && smoothingIterations > 0 {
            smoothInteriorVertices(
                mesh: &working,
                interior: newlyAddedVertices,
                locked: lockedBoundaryVertices,
                iterations: smoothingIterations
            )
            inpaintColors(
                mesh: &working,
                targetVertices: newlyAddedVertices,
                iterations: 8
            )
        }

        working.recomputeVertexNormals()
        let remaining = countBoundaryEdges(triangles: working.triangles)
        let report = HealingReport(
            holesFound: loops.count,
            holesFilled: holesFilled,
            addedTriangles: totalAddedTris,
            remainingBoundaryEdges: remaining
        )
        return (working, report)
    }

    /// Extracts ordered closed boundary edge loops where edges belong to only 1 triangle.
    static func findBoundaryLoops(triangles: [SIMD3<UInt32>]) -> [[UInt32]] {
        var edgeCounts: [UndirectedEdge: Int] = [:]
        var directedEdges: [DirectedEdge] = []
        edgeCounts.reserveCapacity(triangles.count * 2)
        directedEdges.reserveCapacity(triangles.count * 3)

        for tri in triangles {
            let pairs = [(tri.x, tri.y), (tri.y, tri.z), (tri.z, tri.x)]
            for (u, v) in pairs {
                edgeCounts[UndirectedEdge(u, v), default: 0] += 1
                directedEdges.append(DirectedEdge(from: u, to: v))
            }
        }

        // For a boundary edge (u -> v) on an existing triangle, the hole-filling loop traverses (v -> u)
        // so new triangles match the winding order of the surrounding mesh!
        var nextMap: [UInt32: [UInt32]] = [:]
        for de in directedEdges {
            if edgeCounts[UndirectedEdge(de.from, de.to)] == 1 {
                nextMap[de.to, default: []].append(de.from)
            }
        }

        var usedEdges: Set<DirectedEdge> = []
        var loops: [[UInt32]] = []

        for (start, targets) in nextMap {
            for firstNext in targets {
                let firstEdge = DirectedEdge(from: start, to: firstNext)
                if usedEdges.contains(firstEdge) { continue }

                var loop: [UInt32] = [start]
                usedEdges.insert(firstEdge)
                var current = firstNext
                var safety = 0

                while current != start && safety < 2000 {
                    safety += 1
                    loop.append(current)
                    guard let candidates = nextMap[current] else { break }
                    guard let nextNode = candidates.first(where: { !usedEdges.contains(DirectedEdge(from: current, to: $0)) }) else {
                        break
                    }
                    usedEdges.insert(DirectedEdge(from: current, to: nextNode))
                    current = nextNode
                }

                if current == start && loop.count >= 3 {
                    loops.append(loop)
                }
            }
        }

        return loops
    }

    static func countBoundaryEdges(triangles: [SIMD3<UInt32>]) -> Int {
        var edgeCounts: [UndirectedEdge: Int] = [:]
        for tri in triangles {
            edgeCounts[UndirectedEdge(tri.x, tri.y), default: 0] += 1
            edgeCounts[UndirectedEdge(tri.y, tri.z), default: 0] += 1
            edgeCounts[UndirectedEdge(tri.z, tri.x), default: 0] += 1
        }
        return edgeCounts.values.filter { $0 == 1 }.count
    }

    // MARK: - Loop Triangulation (Planar Cut Cap + Ear-Clipping)

    private static func fillLoop(
        _ loop: [UInt32],
        into mesh: inout ScanMesh
    ) -> (addedTriangles: Int, newVertices: [UInt32]) {
        let n = loop.count
        guard n >= 3 else { return (0, []) }

        if n == 3 {
            mesh.triangles.append(SIMD3<UInt32>(loop[0], loop[1], loop[2]))
            mesh.faceClassifications.append(MeshSemanticClass.healedPatch.rawValue)
            return (1, [])
        }

        // Compute loop centroid, average color, and Newell best-fit plane normal
        var centroid = SIMD3<Float>.zero
        var colorSum = SIMD3<Float>.zero
        for idx in loop {
            let vi = Int(idx)
            centroid += mesh.vertices[vi]
            colorSum += mesh.colors[vi]
        }
        centroid /= Float(n)
        let avgColor = colorSum / Float(n)

        var newellNormal = SIMD3<Float>.zero
        for i in 0..<n {
            let curr = mesh.vertices[Int(loop[i])]
            let next = mesh.vertices[Int(loop[(i + 1) % n])]
            newellNormal.x += (curr.y - next.y) * (curr.z + next.z)
            newellNormal.y += (curr.z - next.z) * (curr.x + next.x)
            newellNormal.z += (curr.x - next.x) * (curr.y + next.y)
        }
        let normalLen = simd_length(newellNormal)
        let planeNormal = normalLen > 1e-6 ? (newellNormal / normalLen) : SIMD3<Float>(0, -1, 0)

        // Check planarity to distinguish planar floor/crop cuts from organic curved holes
        var maxPlaneDeviation: Float = 0
        var avgRadius: Float = 0
        for idx in loop {
            let p = mesh.vertices[Int(idx)]
            let distToPlane = abs(simd_dot(p - centroid, planeNormal))
            maxPlaneDeviation = max(maxPlaneDeviation, distToPlane)
            avgRadius += simd_distance(p, centroid)
        }
        avgRadius /= Float(n)

        let isPlanarCut = (avgRadius > 1e-4) && (maxPlaneDeviation / avgRadius < 0.14)

        if isPlanarCut && n <= 16 {
            // Simple planar fan cap for small/medium planar holes
            return appendCenterFan(loop: loop, centroid: centroid, normal: planeNormal, color: avgColor, into: &mesh)
        } else if isPlanarCut {
            // Concentric inward ring + center vertex gives smoother shading & cleaner triangles on large base cuts
            return appendPlanarRingCap(loop: loop, centroid: centroid, normal: planeNormal, color: avgColor, into: &mesh)
        } else {
            // 3D minimum-area ear clipping for non-planar organic holes
            let added = appendEarClippedTriangles(loop: loop, planeNormal: planeNormal, into: &mesh)
            if added > 0 {
                return (added, [])
            }
            // Fallback center fan if loop is heavily self-intersecting in projection
            return appendCenterFan(loop: loop, centroid: centroid, normal: planeNormal, color: avgColor, into: &mesh)
        }
    }

    private static func appendCenterFan(
        loop: [UInt32],
        centroid: SIMD3<Float>,
        normal: SIMD3<Float>,
        color: SIMD3<Float>,
        into mesh: inout ScanMesh
    ) -> (Int, [UInt32]) {
        let centerIdx = UInt32(mesh.vertices.count)
        mesh.vertices.append(centroid)
        mesh.normals.append(normal)
        mesh.colors.append(color)
        mesh.vertexConfidences.append(0.35)
        mesh.vertexIsHealed.append(true)

        var added = 0
        for i in 0..<loop.count {
            let a = loop[i]
            let b = loop[(i + 1) % loop.count]
            mesh.triangles.append(SIMD3<UInt32>(a, b, centerIdx))
            mesh.faceClassifications.append(MeshSemanticClass.healedPatch.rawValue)
            added += 1
        }
        return (added, [centerIdx])
    }

    private static func appendPlanarRingCap(
        loop: [UInt32],
        centroid: SIMD3<Float>,
        normal: SIMD3<Float>,
        color: SIMD3<Float>,
        into mesh: inout ScanMesh
    ) -> (Int, [UInt32]) {
        let n = loop.count
        var ringIndices: [UInt32] = []
        ringIndices.reserveCapacity(n)

        for idx in loop {
            let p = mesh.vertices[Int(idx)]
            let c = mesh.colors[Int(idx)]
            let ringPos = simd_mix(p, centroid, SIMD3<Float>(repeating: 0.48))
            let newIdx = UInt32(mesh.vertices.count)
            mesh.vertices.append(ringPos)
            mesh.normals.append(normal)
            mesh.colors.append(simd_mix(c, color, SIMD3<Float>(repeating: 0.5)))
            mesh.vertexConfidences.append(0.35)
            mesh.vertexIsHealed.append(true)
            ringIndices.append(newIdx)
        }

        let centerIdx = UInt32(mesh.vertices.count)
        mesh.vertices.append(centroid)
        mesh.normals.append(normal)
        mesh.colors.append(color)
        mesh.vertexConfidences.append(0.32)
        mesh.vertexIsHealed.append(true)

        var added = 0
        for i in 0..<n {
            let next = (i + 1) % n
            let b0 = loop[i]
            let b1 = loop[next]
            let r0 = ringIndices[i]
            let r1 = ringIndices[next]

            mesh.triangles.append(SIMD3<UInt32>(b0, b1, r1))
            mesh.faceClassifications.append(MeshSemanticClass.healedPatch.rawValue)
            mesh.triangles.append(SIMD3<UInt32>(b0, r1, r0))
            mesh.faceClassifications.append(MeshSemanticClass.healedPatch.rawValue)
            mesh.triangles.append(SIMD3<UInt32>(r0, r1, centerIdx))
            mesh.faceClassifications.append(MeshSemanticClass.healedPatch.rawValue)
            added += 3
        }

        var created = ringIndices
        created.append(centerIdx)
        return (added, created)
    }

    private static func appendEarClippedTriangles(
        loop: [UInt32],
        planeNormal: SIMD3<Float>,
        into mesh: inout ScanMesh
    ) -> Int {
        // Orthonormal basis on best-fit plane
        let refAxis = abs(planeNormal.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
        let uAxis = simd_normalize(simd_cross(refAxis, planeNormal))
        let vAxis = simd_cross(planeNormal, uAxis)

        func proj2D(_ vi: UInt32) -> SIMD2<Float> {
            let p = mesh.vertices[Int(vi)]
            return SIMD2<Float>(simd_dot(p, uAxis), simd_dot(p, vAxis))
        }

        var poly = loop
        // Ensure counter-clockwise orientation in 2D
        var signedArea: Float = 0
        for i in 0..<poly.count {
            let a = proj2D(poly[i])
            let b = proj2D(poly[(i + 1) % poly.count])
            signedArea += (a.x * b.y - b.x * a.y)
        }
        let orientationSign: Float = signedArea >= 0 ? 1.0 : -1.0

        var added = 0
        var guardCounter = 0
        while poly.count > 3 && guardCounter < loop.count * loop.count {
            guardCounter += 1
            var bestEarIdx: Int? = nil
            var bestScore: Float = .greatestFiniteMagnitude

            for i in 0..<poly.count {
                let prev = poly[(i - 1 + poly.count) % poly.count]
                let curr = poly[i]
                let next = poly[(i + 1) % poly.count]

                let p0 = proj2D(prev)
                let p1 = proj2D(curr)
                let p2 = proj2D(next)

                let cross2D = ((p1.x - p0.x) * (p2.y - p0.y) - (p1.y - p0.y) * (p2.x - p0.x)) * orientationSign
                if cross2D <= 1e-8 { continue }

                var containsPoint = false
                for j in 0..<poly.count where j != i && j != ((i - 1 + poly.count) % poly.count) && j != ((i + 1) % poly.count) {
                    if pointInTriangle2D(proj2D(poly[j]), p0, p1, p2) {
                        containsPoint = true
                        break
                    }
                }
                if containsPoint { continue }

                let edgeDist = simd_distance(mesh.vertices[Int(prev)], mesh.vertices[Int(next)])
                if edgeDist < bestScore {
                    bestScore = edgeDist
                    bestEarIdx = i
                }
            }

            guard let ear = bestEarIdx else { break }
            let prev = poly[(ear - 1 + poly.count) % poly.count]
            let curr = poly[ear]
            let next = poly[(ear + 1) % poly.count]
            mesh.triangles.append(SIMD3<UInt32>(prev, curr, next))
            mesh.faceClassifications.append(MeshSemanticClass.healedPatch.rawValue)
            poly.remove(at: ear)
            added += 1
        }

        if poly.count == 3 {
            mesh.triangles.append(SIMD3<UInt32>(poly[0], poly[1], poly[2]))
            mesh.faceClassifications.append(MeshSemanticClass.healedPatch.rawValue)
            added += 1
        }
        return added
    }

    private static func pointInTriangle2D(_ p: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>) -> Bool {
        func sign(_ p1: SIMD2<Float>, _ p2: SIMD2<Float>, _ p3: SIMD2<Float>) -> Float {
            (p1.x - p3.x) * (p2.y - p3.y) - (p2.x - p3.x) * (p1.y - p3.y)
        }
        let d1 = sign(p, a, b)
        let d2 = sign(p, b, c)
        let d3 = sign(p, c, a)
        let hasNeg = (d1 < 0) || (d2 < 0) || (d3 < 0)
        let hasPos = (d1 > 0) || (d2 > 0) || (d3 > 0)
        return !(hasNeg && hasPos)
    }

    // MARK: - Laplacian Fairing & Harmonic Color Inpainting

    private static func buildAdjacency(vertexCount: Int, triangles: [SIMD3<UInt32>]) -> [Set<UInt32>] {
        var adj = Array(repeating: Set<UInt32>(), count: vertexCount)
        for tri in triangles {
            let a = tri.x, b = tri.y, c = tri.z
            adj[Int(a)].insert(b); adj[Int(a)].insert(c)
            adj[Int(b)].insert(a); adj[Int(b)].insert(c)
            adj[Int(c)].insert(a); adj[Int(c)].insert(b)
        }
        return adj
    }

    static func smoothInteriorVertices(
        mesh: inout ScanMesh,
        interior: Set<UInt32>,
        locked: Set<UInt32>,
        iterations: Int
    ) {
        let adj = buildAdjacency(vertexCount: mesh.vertices.count, triangles: mesh.triangles)
        for _ in 0..<iterations {
            var nextPos = mesh.vertices
            for vIdx in interior where !locked.contains(vIdx) {
                let neighbors = adj[Int(vIdx)]
                guard !neighbors.isEmpty else { continue }
                var avg = SIMD3<Float>.zero
                for n in neighbors { avg += mesh.vertices[Int(n)] }
                avg /= Float(neighbors.count)
                nextPos[Int(vIdx)] = simd_mix(mesh.vertices[Int(vIdx)], avg, SIMD3<Float>(repeating: 0.55))
            }
            mesh.vertices = nextPos
        }
    }

    static func inpaintColors(
        mesh: inout ScanMesh,
        targetVertices: Set<UInt32>,
        iterations: Int
    ) {
        let adj = buildAdjacency(vertexCount: mesh.vertices.count, triangles: mesh.triangles)
        for _ in 0..<iterations {
            var nextColors = mesh.colors
            for vIdx in targetVertices {
                let neighbors = adj[Int(vIdx)]
                guard !neighbors.isEmpty else { continue }
                var sum = SIMD3<Float>.zero
                var wSum: Float = 0
                for n in neighbors {
                    let w: Float = targetVertices.contains(n) ? 1.0 : 2.5
                    sum += mesh.colors[Int(n)] * w
                    wSum += w
                }
                if wSum > 0 {
                    nextColors[Int(vIdx)] = sum / wSum
                }
            }
            mesh.colors = nextColors
        }
    }
}
