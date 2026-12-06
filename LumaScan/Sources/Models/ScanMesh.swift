import Foundation
import simd

struct ScanMesh: Equatable {
    var vertices: [SIMD3<Float>]
    var normals: [SIMD3<Float>]
    var colors: [SIMD3<Float>]
    var uvs: [SIMD2<Float>]
    var triangles: [SIMD3<UInt32>]
    var faceClassifications: [UInt8]
    var vertexConfidences: [Float]
    var vertexIsHealed: [Bool]

    init(
        vertices: [SIMD3<Float>] = [],
        normals: [SIMD3<Float>] = [],
        colors: [SIMD3<Float>] = [],
        uvs: [SIMD2<Float>] = [],
        triangles: [SIMD3<UInt32>] = [],
        faceClassifications: [UInt8] = [],
        vertexConfidences: [Float] = [],
        vertexIsHealed: [Bool] = []
    ) {
        self.vertices = vertices
        self.normals = normals
        self.colors = colors
        self.uvs = uvs
        self.triangles = triangles
        self.faceClassifications = faceClassifications
        self.vertexConfidences = vertexConfidences
        self.vertexIsHealed = vertexIsHealed
    }

    var isEmpty: Bool {
        vertices.isEmpty || triangles.isEmpty
    }

    var hasUVs: Bool {
        !vertices.isEmpty && uvs.count == vertices.count
    }

    mutating func ensureConsistentAttributes() {
        let vCount = vertices.count
        if normals.count != vCount {
            normals = Array(repeating: SIMD3<Float>(0, 1, 0), count: vCount)
            recomputeVertexNormals()
        }
        if colors.count != vCount {
            colors = Array(repeating: SIMD3<Float>(0.78, 0.80, 0.84), count: vCount)
        }
        if !uvs.isEmpty && uvs.count != vCount {
            uvs = []
        }
        if vertexConfidences.count != vCount {
            vertexConfidences = Array(repeating: 0.7, count: vCount)
        }
        if vertexIsHealed.count != vCount {
            vertexIsHealed = Array(repeating: false, count: vCount)
        }
        if faceClassifications.count != triangles.count {
            faceClassifications = Array(repeating: MeshSemanticClass.none.rawValue, count: triangles.count)
        }
    }

    func boundingBox() -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        guard let first = vertices.first else {
            return (.zero, .zero)
        }
        var minV = first
        var maxV = first
        for v in vertices {
            minV = simd_min(minV, v)
            maxV = simd_max(maxV, v)
        }
        return (minV, maxV)
    }

    func centroid() -> SIMD3<Float> {
        guard !vertices.isEmpty else { return .zero }
        var sum = SIMD3<Float>.zero
        for v in vertices {
            sum += v
        }
        return sum / Float(vertices.count)
    }

    mutating func recomputeVertexNormals() {
        guard !vertices.isEmpty else {
            normals = []
            return
        }
        var accum = Array(repeating: SIMD3<Float>.zero, count: vertices.count)
        let vCount = vertices.count
        for tri in triangles {
            let i0 = Int(tri.x)
            let i1 = Int(tri.y)
            let i2 = Int(tri.z)
            guard i0 < vCount, i1 < vCount, i2 < vCount else { continue }
            let e1 = vertices[i1] - vertices[i0]
            let e2 = vertices[i2] - vertices[i0]
            let crossN = simd_cross(e1, e2)
            accum[i0] += crossN
            accum[i1] += crossN
            accum[i2] += crossN
        }
        normals = accum.map { n in
            let len = simd_length(n)
            return len > 1e-7 ? (n / len) : SIMD3<Float>(0, 1, 0)
        }
    }

    /// Computes per-vertex dominant semantic classification from incident faces.
    func vertexClassifications() -> [UInt8] {
        var counts: [[UInt8: Int]] = Array(repeating: [:], count: vertices.count)
        for (faceIdx, tri) in triangles.enumerated() {
            let cls = faceIdx < faceClassifications.count ? faceClassifications[faceIdx] : 0
            let indices = [Int(tri.x), Int(tri.y), Int(tri.z)]
            for idx in indices where idx < vertices.count {
                counts[idx][cls, default: 0] += 1
            }
        }
        return counts.map { map in
            map.max(by: { $0.value < $1.value })?.key ?? 0
        }
    }

    /// Finds well-separated low-confidence or healed clusters to suggest Heal/Rescan targets.
    func lowConfidenceHotspots(maxCount: Int = 4, minSeparation: Float = 0.22) -> [HealRegion] {
        guard !vertices.isEmpty else { return [] }
        var candidates: [(pos: SIMD3<Float>, score: Float)] = []
        let step = max(1, vertices.count / 4000)
        for i in stride(from: 0, to: vertices.count, by: step) {
            let conf = i < vertexConfidences.count ? vertexConfidences[i] : 1.0
            let healed = i < vertexIsHealed.count ? vertexIsHealed[i] : false
            if conf < 0.48 || healed {
                let priority = (healed ? 0.5 : 0.0) + (1.0 - conf)
                candidates.append((vertices[i], priority))
            }
        }
        candidates.sort { $0.score > $1.score }
        var selected: [HealRegion] = []
        for c in candidates {
            let tooClose = selected.contains { simd_distance($0.center, c.pos) < minSeparation }
            if !tooClose {
                selected.append(HealRegion(center: c.pos, radius: 0.20))
                if selected.count >= maxCount { break }
            }
        }
        return selected
    }

    /// Returns a compact copy keeping only vertices referenced by surviving triangles.
    func compacted() -> ScanMesh {
        guard !triangles.isEmpty else { return ScanMesh() }
        let keepUVs = hasUVs
        var remap = Array(repeating: UInt32.max, count: vertices.count)
        var newVertices: [SIMD3<Float>] = []
        var newNormals: [SIMD3<Float>] = []
        var newColors: [SIMD3<Float>] = []
        var newUVs: [SIMD2<Float>] = []
        var newConf: [Float] = []
        var newHealed: [Bool] = []
        var newTriangles: [SIMD3<UInt32>] = []
        var newFaceClasses: [UInt8] = []

        newVertices.reserveCapacity(vertices.count)
        newTriangles.reserveCapacity(triangles.count)

        func mapIndex(_ old: UInt32) -> UInt32? {
            let i = Int(old)
            guard i >= 0, i < vertices.count else { return nil }
            if remap[i] == UInt32.max {
                let nextIdx = UInt32(newVertices.count)
                remap[i] = nextIdx
                newVertices.append(vertices[i])
                newNormals.append(i < normals.count ? normals[i] : SIMD3<Float>(0, 1, 0))
                newColors.append(i < colors.count ? colors[i] : SIMD3<Float>(0.78, 0.80, 0.84))
                if keepUVs {
                    newUVs.append(uvs[i])
                }
                newConf.append(i < vertexConfidences.count ? vertexConfidences[i] : 0.7)
                newHealed.append(i < vertexIsHealed.count ? vertexIsHealed[i] : false)
            }
            return remap[i]
        }

        for (faceIdx, tri) in triangles.enumerated() {
            guard let a = mapIndex(tri.x),
                  let b = mapIndex(tri.y),
                  let c = mapIndex(tri.z),
                  a != b, b != c, a != c else { continue }
            newTriangles.append(SIMD3<UInt32>(a, b, c))
            let cls = faceIdx < faceClassifications.count ? faceClassifications[faceIdx] : 0
            newFaceClasses.append(cls)
        }

        return ScanMesh(
            vertices: newVertices,
            normals: newNormals,
            colors: newColors,
            uvs: newUVs,
            triangles: newTriangles,
            faceClassifications: newFaceClasses,
            vertexConfidences: newConf,
            vertexIsHealed: newHealed
        )
    }

    // MARK: - Binary Serialization ("LMSA" v1 & v2)

    enum SerializationError: Error {
        case invalidHeader
        case corruptedPayload
    }

    func encodeBinary() -> Data {
        var mesh = self
        mesh.ensureConsistentAttributes()
        let vCount = UInt32(mesh.vertices.count)
        let tCount = UInt32(mesh.triangles.count)
        let writeUVs = mesh.hasUVs
        let version: UInt32 = writeUVs ? 2 : 1

        var data = Data()
        data.reserveCapacity(16 + Int(vCount) * (writeUVs ? 49 : 41) + Int(tCount) * 13)
        data.append(contentsOf: [0x4C, 0x4D, 0x53, 0x41]) // "LMSA"
        appendUInt32(&data, version)
        appendUInt32(&data, vCount)
        appendUInt32(&data, tCount)

        for v in mesh.vertices { appendSIMD3Float(&data, v) }
        for n in mesh.normals { appendSIMD3Float(&data, n) }
        for c in mesh.colors { appendSIMD3Float(&data, c) }
        if writeUVs {
            for uv in mesh.uvs {
                appendFloat(&data, uv.x)
                appendFloat(&data, uv.y)
            }
        }
        for f in mesh.vertexConfidences { appendFloat(&data, f) }
        for h in mesh.vertexIsHealed { data.append(h ? 1 : 0) }
        for t in mesh.triangles {
            appendUInt32(&data, t.x)
            appendUInt32(&data, t.y)
            appendUInt32(&data, t.z)
        }
        data.append(contentsOf: mesh.faceClassifications)
        return data
    }

    static func decodeBinary(_ data: Data) throws -> ScanMesh {
        guard data.count >= 16 else { throw SerializationError.invalidHeader }
        let magic = Array(data[0..<4])
        guard magic == [0x4C, 0x4D, 0x53, 0x41] else { throw SerializationError.invalidHeader }

        var offset = 4
        let version = try readUInt32(data, offset: &offset)
        guard version == 1 || version == 2 else { throw SerializationError.invalidHeader }

        let vCount = Int(try readUInt32(data, offset: &offset))
        let tCount = Int(try readUInt32(data, offset: &offset))
        let hasUVSection = (version == 2)

        let perVertexBytes = 12 + 12 + 12 + (hasUVSection ? 8 : 0) + 4 + 1
        let expectedSize = 16 + vCount * perVertexBytes + tCount * 13
        guard data.count >= expectedSize else { throw SerializationError.corruptedPayload }

        var vertices: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var colors: [SIMD3<Float>] = []
        var uvs: [SIMD2<Float>] = []
        var confidences: [Float] = []
        var healed: [Bool] = []
        var triangles: [SIMD3<UInt32>] = []
        var faceClasses: [UInt8] = []

        vertices.reserveCapacity(vCount)
        normals.reserveCapacity(vCount)
        colors.reserveCapacity(vCount)
        if hasUVSection { uvs.reserveCapacity(vCount) }
        confidences.reserveCapacity(vCount)
        healed.reserveCapacity(vCount)
        triangles.reserveCapacity(tCount)
        faceClasses.reserveCapacity(tCount)

        for _ in 0..<vCount { vertices.append(try readSIMD3Float(data, offset: &offset)) }
        for _ in 0..<vCount { normals.append(try readSIMD3Float(data, offset: &offset)) }
        for _ in 0..<vCount { colors.append(try readSIMD3Float(data, offset: &offset)) }
        if hasUVSection {
            for _ in 0..<vCount {
                let u = try readFloat(data, offset: &offset)
                let v = try readFloat(data, offset: &offset)
                uvs.append(SIMD2<Float>(u, v))
            }
        }
        for _ in 0..<vCount { confidences.append(try readFloat(data, offset: &offset)) }
        for _ in 0..<vCount {
            healed.append(data[offset] != 0)
            offset += 1
        }
        for _ in 0..<tCount {
            let a = try readUInt32(data, offset: &offset)
            let b = try readUInt32(data, offset: &offset)
            let c = try readUInt32(data, offset: &offset)
            triangles.append(SIMD3<UInt32>(a, b, c))
        }
        faceClasses.append(contentsOf: data[offset..<(offset + tCount)])

        return ScanMesh(
            vertices: vertices,
            normals: normals,
            colors: colors,
            uvs: uvs,
            triangles: triangles,
            faceClassifications: faceClasses,
            vertexConfidences: confidences,
            vertexIsHealed: healed
        )
    }
}

// MARK: - Little-Endian Binary Helpers

private func appendUInt32(_ data: inout Data, _ value: UInt32) {
    var le = value.littleEndian
    withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
}

private func appendFloat(_ data: inout Data, _ value: Float) {
    appendUInt32(&data, value.bitPattern)
}

private func appendSIMD3Float(_ data: inout Data, _ v: SIMD3<Float>) {
    appendFloat(&data, v.x)
    appendFloat(&data, v.y)
    appendFloat(&data, v.z)
}

private func readUInt32(_ data: Data, offset: inout Int) throws -> UInt32 {
    guard offset + 4 <= data.count else { throw ScanMesh.SerializationError.corruptedPayload }
    var value: UInt32 = 0
    _ = withUnsafeMutableBytes(of: &value) { dst in
        data.copyBytes(to: dst, from: offset..<(offset + 4))
    }
    offset += 4
    return UInt32(littleEndian: value)
}

private func readFloat(_ data: Data, offset: inout Int) throws -> Float {
    Float(bitPattern: try readUInt32(data, offset: &offset))
}

private func readSIMD3Float(_ data: Data, offset: inout Int) throws -> SIMD3<Float> {
    let x = try readFloat(data, offset: &offset)
    let y = try readFloat(data, offset: &offset)
    let z = try readFloat(data, offset: &offset)
    return SIMD3<Float>(x, y, z)
}
