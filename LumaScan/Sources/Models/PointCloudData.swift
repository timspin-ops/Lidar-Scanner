import Foundation
import simd

struct ColoredPoint: Equatable {
    var position: SIMD3<Float>
    var color: SIMD3<Float>
    var confidence: Float
    var classification: UInt8

    init(
        position: SIMD3<Float>,
        color: SIMD3<Float>,
        confidence: Float = 1.0,
        classification: UInt8 = 0
    ) {
        self.position = position
        self.color = color
        self.confidence = confidence
        self.classification = classification
    }
}

struct PointCloudData: Equatable {
    var points: [ColoredPoint]

    init(points: [ColoredPoint] = []) {
        self.points = points
    }

    var isEmpty: Bool { points.isEmpty }
    var count: Int { points.count }

    // MARK: - Binary Serialization ("LMPC" v1)

    enum SerializationError: Error {
        case invalidHeader
        case corruptedPayload
    }

    func encodeBinary() -> Data {
        var data = Data()
        data.reserveCapacity(12 + points.count * 29)
        data.append(contentsOf: [0x4C, 0x4D, 0x50, 0x43]) // "LMPC"
        var version = UInt32(1).littleEndian
        withUnsafeBytes(of: &version) { data.append(contentsOf: $0) }
        var count = UInt32(points.count).littleEndian
        withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }

        for pt in points {
            let floats: [Float] = [
                pt.position.x, pt.position.y, pt.position.z,
                pt.color.x, pt.color.y, pt.color.z,
                pt.confidence
            ]
            for f in floats {
                var bits = f.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
            }
            data.append(pt.classification)
        }
        return data
    }

    static func decodeBinary(_ data: Data) throws -> PointCloudData {
        guard data.count >= 12 else { throw SerializationError.invalidHeader }
        guard Array(data[0..<4]) == [0x4C, 0x4D, 0x50, 0x43] else {
            throw SerializationError.invalidHeader
        }
        let version = readUInt32LE(data, at: 4)
        guard version == 1 else { throw SerializationError.invalidHeader }
        let count = Int(readUInt32LE(data, at: 8))
        guard data.count >= 12 + count * 29 else { throw SerializationError.corruptedPayload }

        var result: [ColoredPoint] = []
        result.reserveCapacity(count)
        var offset = 12
        for _ in 0..<count {
            let px = Float(bitPattern: readUInt32LE(data, at: offset)); offset += 4
            let py = Float(bitPattern: readUInt32LE(data, at: offset)); offset += 4
            let pz = Float(bitPattern: readUInt32LE(data, at: offset)); offset += 4
            let cr = Float(bitPattern: readUInt32LE(data, at: offset)); offset += 4
            let cg = Float(bitPattern: readUInt32LE(data, at: offset)); offset += 4
            let cb = Float(bitPattern: readUInt32LE(data, at: offset)); offset += 4
            let conf = Float(bitPattern: readUInt32LE(data, at: offset)); offset += 4
            let cls = data[offset]; offset += 1
            result.append(ColoredPoint(
                position: SIMD3<Float>(px, py, pz),
                color: SIMD3<Float>(cr, cg, cb),
                confidence: conf,
                classification: cls
            ))
        }
        return PointCloudData(points: result)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &value) { dst in
            data.copyBytes(to: dst, from: offset..<(offset + 4))
        }
        return UInt32(littleEndian: value)
    }
}

/// Thread-safe spatial voxel accumulator that deduplicates LiDAR depth samples,
/// averages position/color by confidence weight, and filters isolated noise outliers.
final class SpatialVoxelGrid {
    struct VoxelKey: Hashable {
        let x: Int32
        let y: Int32
        let z: Int32
    }

    private struct VoxelAccumulator {
        var weightedPosition: SIMD3<Float>
        var weightedColor: SIMD3<Float>
        var totalWeight: Float
        var maxConfidence: Float
        var observations: UInt16
        var classification: UInt8
    }

    let voxelSize: Float
    private let lock = NSLock()
    private var voxels: [VoxelKey: VoxelAccumulator] = [:]
    private let maxVoxelCount: Int

    init(voxelSize: Float = 0.008, maxVoxelCount: Int = 350_000) {
        self.voxelSize = max(0.002, voxelSize)
        self.maxVoxelCount = maxVoxelCount
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return voxels.count
    }

    func reset() {
        lock.lock()
        voxels.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    func insert(
        position: SIMD3<Float>,
        color: SIMD3<Float>,
        confidence: Float,
        classification: UInt8 = 0,
        weightMultiplier: Float = 1.0
    ) {
        let key = voxelKey(for: position)
        let w = max(0.05, confidence * weightMultiplier)

        lock.lock()
        defer { lock.unlock() }

        if var existing = voxels[key] {
            existing.weightedPosition += position * w
            existing.weightedColor += color * w
            existing.totalWeight += w
            existing.maxConfidence = max(existing.maxConfidence, confidence)
            if existing.observations < UInt16.max {
                existing.observations += 1
            }
            if classification != 0 {
                existing.classification = classification
            }
            voxels[key] = existing
        } else if voxels.count < maxVoxelCount {
            voxels[key] = VoxelAccumulator(
                weightedPosition: position * w,
                weightedColor: color * w,
                totalWeight: w,
                maxConfidence: confidence,
                observations: 1,
                classification: classification
            )
        }
    }

    /// Replaces or updates points inside a spherical Heal region with fresh high-weight observations.
    func replaceRegion(center: SIMD3<Float>, radius: Float, with points: [ColoredPoint]) {
        let rSq = radius * radius
        lock.lock()
        let keysToRemove = voxels.compactMap { key, acc -> VoxelKey? in
            let p = acc.weightedPosition / max(1e-6, acc.totalWeight)
            return simd_length_squared(p - center) <= rSq ? key : nil
        }
        for key in keysToRemove {
            voxels.removeValue(forKey: key)
        }
        lock.unlock()

        for pt in points where simd_length_squared(pt.position - center) <= rSq {
            insert(
                position: pt.position,
                color: pt.color,
                confidence: pt.confidence,
                classification: pt.classification,
                weightMultiplier: 2.0
            )
        }
    }

    /// Seeds the voxel grid from an existing PointCloudData (used during Heal/Rescan).
    func seed(from cloud: PointCloudData) {
        for pt in cloud.points {
            insert(
                position: pt.position,
                color: pt.color,
                confidence: pt.confidence,
                classification: pt.classification,
                weightMultiplier: 1.0
            )
        }
    }

    /// Extracts a clean point cloud with optional neighbor-based outlier filtering.
    func extractPointCloud(
        minObservations: UInt16 = 1,
        applyOutlierFilter: Bool = true
    ) -> PointCloudData {
        lock.lock()
        let snapshot = voxels
        lock.unlock()

        guard !snapshot.isEmpty else { return PointCloudData() }

        var result: [ColoredPoint] = []
        result.reserveCapacity(snapshot.count)

        for (key, acc) in snapshot {
            guard acc.observations >= minObservations else { continue }
            if applyOutlierFilter && snapshot.count > 64 && acc.observations == 1 {
                var neighborHits = 0
                for dx in Int32(-1)...Int32(1) {
                    for dy in Int32(-1)...Int32(1) {
                        for dz in Int32(-1)...Int32(1) {
                            if dx == 0 && dy == 0 && dz == 0 { continue }
                            let nk = VoxelKey(x: key.x + dx, y: key.y + dy, z: key.z + dz)
                            if snapshot[nk] != nil {
                                neighborHits += 1
                                if neighborHits >= 2 { break }
                            }
                        }
                        if neighborHits >= 2 { break }
                    }
                    if neighborHits >= 2 { break }
                }
                if neighborHits < 2 { continue }
            }

            let invW = 1.0 / max(1e-6, acc.totalWeight)
            let pos = acc.weightedPosition * invW
            let col = simd_clamp(acc.weightedColor * invW, .zero, SIMD3<Float>(repeating: 1))
            let obsBoost = min(1.0, Float(acc.observations) / 4.0)
            let finalConf = simd_clamp(0.6 * acc.maxConfidence + 0.4 * obsBoost, 0, 1)

            result.append(ColoredPoint(
                position: pos,
                color: col,
                confidence: finalConf,
                classification: acc.classification
            ))
        }

        return PointCloudData(points: result)
    }

    /// Queries the confidence & density score near a 3D point (used to score mesh vertices).
    func localConfidence(near position: SIMD3<Float>) -> Float {
        let base = voxelKey(for: position)
        lock.lock()
        defer { lock.unlock() }

        var best: Float = 0
        var neighborSum: Float = 0
        var hits = 0
        for dx in Int32(-1)...Int32(1) {
            for dy in Int32(-1)...Int32(1) {
                for dz in Int32(-1)...Int32(1) {
                    let k = VoxelKey(x: base.x + dx, y: base.y + dy, z: base.z + dz)
                    if let acc = voxels[k] {
                        let obsScore = min(1.0, Float(acc.observations) / 4.0)
                        let score = 0.65 * acc.maxConfidence + 0.35 * obsScore
                        best = max(best, score)
                        neighborSum += score
                        hits += 1
                    }
                }
            }
        }
        guard hits > 0 else { return 0.2 }
        return simd_clamp(0.5 * best + 0.5 * (neighborSum / Float(hits)), 0.1, 1.0)
    }

    /// Returns packed SIMD4 pairs (pos+conf, color+size) ready for Metal GPU rendering.
    func snapshotRenderVertices(maxCount: Int = 90_000) -> [(SIMD4<Float>, SIMD4<Float>)] {
        lock.lock()
        let snapshot = voxels
        lock.unlock()

        guard !snapshot.isEmpty else { return [] }
        let strideStep = max(1, snapshot.count / maxCount)
        var packed: [(SIMD4<Float>, SIMD4<Float>)] = []
        packed.reserveCapacity(min(snapshot.count, maxCount))

        var idx = 0
        for (_, acc) in snapshot {
            defer { idx += 1 }
            if idx % strideStep != 0 { continue }
            let invW = 1.0 / max(1e-6, acc.totalWeight)
            let p = acc.weightedPosition * invW
            let c = simd_clamp(acc.weightedColor * invW, .zero, SIMD3<Float>(repeating: 1))
            let obsScore = min(1.0, Float(acc.observations) / 3.0)
            let conf = 0.6 * acc.maxConfidence + 0.4 * obsScore
            packed.append((
                SIMD4<Float>(p.x, p.y, p.z, conf),
                SIMD4<Float>(c.x, c.y, c.z, 5.5)
            ))
        }
        return packed
    }

    private func voxelKey(for p: SIMD3<Float>) -> VoxelKey {
        VoxelKey(
            x: Int32(floor(p.x / voxelSize)),
            y: Int32(floor(p.y / voxelSize)),
            z: Int32(floor(p.z / voxelSize))
        )
    }
}
