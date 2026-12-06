import CoreGraphics
import Foundation
import simd

enum HealFusionEngine {
    /// Fuses freshly scanned high-resolution geometry, point cloud samples, and close-up keyframes
    /// into an existing ScanMesh strictly inside the user's selected HealRegion.
    static func fuseHealPass(
        existingMesh: ScanMesh,
        existingCloud: PointCloudData,
        healRegion: HealRegion,
        newRawMesh: ScanMesh,
        newCloud: PointCloudData,
        newKeyframes: [KeyframeRecord] = [],
        newKeyframeImages: [UUID: CGImage] = [:]
    ) -> (mesh: ScanMesh, cloud: PointCloudData) {
        var base = existingMesh
        base.ensureConsistentAttributes()
        var patch = newRawMesh
        patch.ensureConsistentAttributes()

        let center = healRegion.center
        let radius = max(0.05, healRegion.radius)
        let innerRadiusSq = (radius * 0.90) * (radius * 0.90)
        let outerRadiusSq = (radius * 1.05) * (radius * 1.05)

        // 1. Keep existing triangles outside the inner heal sphere
        var keptTris: [SIMD3<UInt32>] = []
        var keptClasses: [UInt8] = []
        keptTris.reserveCapacity(base.triangles.count)

        for (fIdx, tri) in base.triangles.enumerated() {
            let v0 = base.vertices[Int(tri.x)]
            let v1 = base.vertices[Int(tri.y)]
            let v2 = base.vertices[Int(tri.z)]
            let centroid = (v0 + v1 + v2) / 3.0
            let dSq = simd_length_squared(centroid - center)
            let isInside = dSq <= innerRadiusSq
            if !isInside {
                keptTris.append(tri)
                keptClasses.append(fIdx < base.faceClassifications.count ? base.faceClassifications[fIdx] : 0)
            }
        }

        let trimmedBase = ScanMesh(
            vertices: base.vertices,
            normals: base.normals,
            colors: base.colors,
            triangles: keptTris,
            faceClassifications: keptClasses,
            vertexConfidences: base.vertexConfidences,
            vertexIsHealed: base.vertexIsHealed
        ).compacted()

        // 2. Extract new triangles from the rescan inside the heal sphere
        var patchTris: [SIMD3<UInt32>] = []
        var patchClasses: [UInt8] = []
        for (fIdx, tri) in patch.triangles.enumerated() {
            let v0 = patch.vertices[Int(tri.x)]
            let v1 = patch.vertices[Int(tri.y)]
            let v2 = patch.vertices[Int(tri.z)]
            let centroid = (v0 + v1 + v2) / 3.0
            if simd_length_squared(centroid - center) <= outerRadiusSq {
                patchTris.append(tri)
                patchClasses.append(fIdx < patch.faceClassifications.count ? patch.faceClassifications[fIdx] : 0)
            }
        }

        var trimmedPatch = ScanMesh(
            vertices: patch.vertices,
            normals: patch.normals,
            colors: patch.colors,
            triangles: patchTris,
            faceClassifications: patchClasses,
            vertexConfidences: patch.vertexConfidences.map { max($0, 0.90) },
            vertexIsHealed: Array(repeating: false, count: patch.vertices.count)
        ).compacted()

        // Re-texture patch from crisp new keyframes before stitching
        if !trimmedPatch.isEmpty && !newKeyframes.isEmpty {
            MeshTexturer.colorizeMesh(
                &trimmedPatch,
                keyframes: newKeyframes,
                imagesByID: newKeyframeImages,
                fallbackCloud: newCloud
            )
        }

        // If new rescan had no triangles inside the sphere, keep original trimmed/healed mesh
        guard !trimmedPatch.isEmpty else {
            return (existingMesh, existingCloud)
        }

        // 3. Merge base and patch, welding vertices along the seam ring (0.85r ... 1.10r)
        let fusedCloud = fusePointCloud(existing: existingCloud, newCloud: newCloud, region: healRegion)
        var combined = mergeWithSeamWeld(base: trimmedBase, patch: trimmedPatch, center: center, radius: radius)

        // 4. Heal any tiny boundary slits left at the seam border
        let (healedMesh, _) = MeshHealer.healCutsAndHoles(mesh: combined, maxLoopEdgeCount: 160, smoothingIterations: 2)
        combined = healedMesh

        // Mark boundary-zone vertices smooth and boost confidence of rescanned patch
        var seamVertices: Set<UInt32> = []
        for (idx, pos) in combined.vertices.enumerated() {
            let d = simd_distance(pos, center)
            if d >= radius * 0.82 && d <= radius * 1.12 {
                seamVertices.insert(UInt32(idx))
            }
        }
        if !seamVertices.isEmpty {
            MeshHealer.smoothInteriorVertices(mesh: &combined, interior: seamVertices, locked: [], iterations: 2)
        }
        combined.recomputeVertexNormals()
        return (combined, fusedCloud)
    }

    private static func mergeWithSeamWeld(
        base: ScanMesh,
        patch: ScanMesh,
        center: SIMD3<Float>,
        radius: Float
    ) -> ScanMesh {
        let seamTolerance: Float = 0.008
        struct SeamKey: Hashable { let x: Int32; let y: Int32; let z: Int32 }

        func keyFor(_ p: SIMD3<Float>) -> SeamKey {
            SeamKey(
                x: Int32((p.x / seamTolerance).rounded()),
                y: Int32((p.y / seamTolerance).rounded()),
                z: Int32((p.z / seamTolerance).rounded())
            )
        }

        var vertices = base.vertices
        var normals = base.normals
        var colors = base.colors
        var confidences = base.vertexConfidences
        var healed = base.vertexIsHealed
        var triangles = base.triangles
        var faceClasses = base.faceClassifications

        var seamMap: [SeamKey: UInt32] = [:]
        for (idx, pos) in base.vertices.enumerated() {
            let dist = simd_distance(pos, center)
            if dist >= radius * 0.78 && dist <= radius * 1.18 {
                seamMap[keyFor(pos)] = UInt32(idx)
            }
        }

        var patchRemap = Array(repeating: UInt32(0), count: patch.vertices.count)
        for i in 0..<patch.vertices.count {
            let p = patch.vertices[i]
            let key = keyFor(p)
            if let baseIdx = seamMap[key] {
                let bi = Int(baseIdx)
                vertices[bi] = simd_mix(vertices[bi], p, SIMD3<Float>(repeating: 0.5))
                colors[bi] = simd_mix(colors[bi], patch.colors[i], SIMD3<Float>(repeating: 0.5))
                confidences[bi] = max(confidences[bi], patch.vertexConfidences[i])
                healed[bi] = false
                patchRemap[i] = baseIdx
            } else {
                let newIdx = UInt32(vertices.count)
                patchRemap[i] = newIdx
                vertices.append(p)
                normals.append(patch.normals[i])
                colors.append(patch.colors[i])
                confidences.append(patch.vertexConfidences[i])
                healed.append(false)
            }
        }

        for (fIdx, tri) in patch.triangles.enumerated() {
            let a = patchRemap[Int(tri.x)]
            let b = patchRemap[Int(tri.y)]
            let c = patchRemap[Int(tri.z)]
            guard a != b, b != c, a != c else { continue }
            triangles.append(SIMD3<UInt32>(a, b, c))
            faceClasses.append(fIdx < patch.faceClassifications.count ? patch.faceClassifications[fIdx] : 0)
        }

        return ScanMesh(
            vertices: vertices,
            normals: normals,
            colors: colors,
            triangles: triangles,
            faceClassifications: faceClasses,
            vertexConfidences: confidences,
            vertexIsHealed: healed
        )
    }

    private static func fusePointCloud(
        existing: PointCloudData,
        newCloud: PointCloudData,
        region: HealRegion
    ) -> PointCloudData {
        let grid = SpatialVoxelGrid(voxelSize: 0.005)
        grid.seed(from: existing)
        grid.replaceRegion(center: region.center, radius: region.radius, with: newCloud.points)
        return grid.extractPointCloud(minObservations: 1, applyOutlierFilter: true)
    }
}
