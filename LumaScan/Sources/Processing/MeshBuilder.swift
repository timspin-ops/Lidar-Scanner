import ARKit
import Foundation
import simd

struct RawMeshChunk {
    var vertices: [SIMD3<Float>]
    var normals: [SIMD3<Float>]
    var triangles: [SIMD3<UInt32>]
    var faceClassifications: [UInt8]
}

enum MeshBuilder {
    private struct WeldKey: Hashable {
        let x: Int32
        let y: Int32
        let z: Int32
    }

    /// Extracts world-space geometry from ARKit mesh anchors and welds duplicate chunk-seam vertices.
    static func buildWeldedMesh(
        from anchors: [ARMeshAnchor],
        voxelGrid: SpatialVoxelGrid? = nil,
        weldTolerance: Float = 0.002
    ) -> ScanMesh {
        var chunks: [RawMeshChunk] = []
        chunks.reserveCapacity(anchors.count)

        for anchor in anchors {
            let geom = anchor.geometry
            let t = anchor.transform
            let vSrc = geom.vertices
            let nSrc = geom.normals
            let fElem = geom.faces
            let cSrc = geom.classification

            var chunkVerts: [SIMD3<Float>] = []
            var chunkNorms: [SIMD3<Float>] = []
            chunkVerts.reserveCapacity(vSrc.count)
            chunkNorms.reserveCapacity(vSrc.count)

            let vPtr = vSrc.buffer.contents().advanced(by: vSrc.offset)
            let nPtr = nSrc.buffer.contents().advanced(by: nSrc.offset)

            for i in 0..<vSrc.count {
                var lv = SIMD3<Float>.zero
                memcpy(&lv, vPtr.advanced(by: i * vSrc.stride), MemoryLayout<SIMD3<Float>>.size)
                let wp4 = t * SIMD4<Float>(lv.x, lv.y, lv.z, 1.0)
                chunkVerts.append(SIMD3<Float>(wp4.x, wp4.y, wp4.z))

                var ln = SIMD3<Float>(0, 1, 0)
                if i < nSrc.count {
                    memcpy(&ln, nPtr.advanced(by: i * nSrc.stride), MemoryLayout<SIMD3<Float>>.size)
                }
                let wn4 = t * SIMD4<Float>(ln.x, ln.y, ln.z, 0.0)
                let wn = SIMD3<Float>(wn4.x, wn4.y, wn4.z)
                let len = simd_length(wn)
                chunkNorms.append(len > 1e-6 ? wn / len : SIMD3<Float>(0, 1, 0))
            }

            var chunkTris: [SIMD3<UInt32>] = []
            var chunkClasses: [UInt8] = []
            chunkTris.reserveCapacity(fElem.count)
            chunkClasses.reserveCapacity(fElem.count)

            let fPtr = fElem.buffer.contents()
            let cPtr = cSrc?.buffer.contents().advanced(by: cSrc?.offset ?? 0)

            for f in 0..<fElem.count {
                let base = f * 3 * fElem.bytesPerIndex
                let i0 = readIndex(fPtr, offset: base, bytesPerIndex: fElem.bytesPerIndex)
                let i1 = readIndex(fPtr, offset: base + fElem.bytesPerIndex, bytesPerIndex: fElem.bytesPerIndex)
                let i2 = readIndex(fPtr, offset: base + fElem.bytesPerIndex * 2, bytesPerIndex: fElem.bytesPerIndex)
                guard i0 < chunkVerts.count, i1 < chunkVerts.count, i2 < chunkVerts.count else { continue }
                chunkTris.append(SIMD3<UInt32>(UInt32(i0), UInt32(i1), UInt32(i2)))

                var cls: UInt8 = 0
                if let cSrc, let cPtr, f < cSrc.count {
                    cls = cPtr.advanced(by: f * cSrc.stride).assumingMemoryBound(to: UInt8.self).pointee
                }
                chunkClasses.append(cls)
            }

            chunks.append(RawMeshChunk(
                vertices: chunkVerts,
                normals: chunkNorms,
                triangles: chunkTris,
                faceClassifications: chunkClasses
            ))
        }

        return buildWeldedMesh(fromChunks: chunks, voxelGrid: voxelGrid, weldTolerance: weldTolerance)
    }

    /// Pure-Swift chunk welder (also directly unit-tested without ARMeshAnchor).
    static func buildWeldedMesh(
        fromChunks chunks: [RawMeshChunk],
        voxelGrid: SpatialVoxelGrid? = nil,
        weldTolerance: Float = 0.002
    ) -> ScanMesh {
        let tol = max(0.0005, weldTolerance)
        var map: [WeldKey: UInt32] = [:]
        var vertices: [SIMD3<Float>] = []
        var normalSums: [SIMD3<Float>] = []
        var counts: [Int] = []
        var triangles: [SIMD3<UInt32>] = []
        var faceClasses: [UInt8] = []

        func weldVertex(_ pos: SIMD3<Float>, _ norm: SIMD3<Float>) -> UInt32 {
            let key = WeldKey(
                x: Int32((pos.x / tol).rounded()),
                y: Int32((pos.y / tol).rounded()),
                z: Int32((pos.z / tol).rounded())
            )
            if let existing = map[key] {
                let idx = Int(existing)
                vertices[idx] += pos
                normalSums[idx] += norm
                counts[idx] += 1
                return existing
            }
            let newIdx = UInt32(vertices.count)
            map[key] = newIdx
            vertices.append(pos)
            normalSums.append(norm)
            counts.append(1)
            return newIdx
        }

        for chunk in chunks {
            var localMap: [UInt32] = []
            localMap.reserveCapacity(chunk.vertices.count)
            for i in 0..<chunk.vertices.count {
                let n = i < chunk.normals.count ? chunk.normals[i] : SIMD3<Float>(0, 1, 0)
                localMap.append(weldVertex(chunk.vertices[i], n))
            }

            for (faceIdx, tri) in chunk.triangles.enumerated() {
                let i0 = Int(tri.x)
                let i1 = Int(tri.y)
                let i2 = Int(tri.z)
                guard i0 < localMap.count, i1 < localMap.count, i2 < localMap.count else { continue }
                let a = localMap[i0]
                let b = localMap[i1]
                let c = localMap[i2]
                guard a != b, b != c, a != c else { continue }
                triangles.append(SIMD3<UInt32>(a, b, c))
                let cls = faceIdx < chunk.faceClassifications.count ? chunk.faceClassifications[faceIdx] : 0
                faceClasses.append(cls)
            }
        }

        for i in 0..<vertices.count {
            let cnt = Float(max(1, counts[i]))
            vertices[i] /= cnt
        }

        let confidences: [Float] = vertices.map { v in
            voxelGrid?.localConfidence(near: v) ?? 0.72
        }

        var mesh = ScanMesh(
            vertices: vertices,
            normals: normalSums,
            colors: Array(repeating: SIMD3<Float>(0.76, 0.78, 0.82), count: vertices.count),
            triangles: triangles,
            faceClassifications: faceClasses,
            vertexConfidences: confidences,
            vertexIsHealed: Array(repeating: false, count: vertices.count)
        )
        mesh.recomputeVertexNormals()
        return mesh
    }

    private static func readIndex(_ ptr: UnsafeMutableRawPointer, offset: Int, bytesPerIndex: Int) -> Int {
        if bytesPerIndex == 2 {
            var v: UInt16 = 0
            memcpy(&v, ptr.advanced(by: offset), 2)
            return Int(v)
        } else {
            var v: UInt32 = 0
            memcpy(&v, ptr.advanced(by: offset), 4)
            return Int(v)
        }
    }
}
