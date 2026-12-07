import CoreVideo
import Foundation
import simd

/// Compact quantized depth map stored with keyframes for occlusion-aware UV texture baking.
struct KeyframeDepthMap {
    let width: Int
    let height: Int
    /// Depth in meters per pixel (0 = invalid / unobserved).
    let depthsMeters: [Float]

    func sampleBilinear(u: Float, v: Float) -> Float? {
        let fx = u * Float(width)
        let fy = v * Float(height)
        let ix = Int(fx.rounded())
        let iy = Int(fy.rounded())
        guard ix >= 0, ix < width, iy >= 0, iy < height else { return nil }
        let d = depthsMeters[iy * width + ix]
        return d > 0.05 ? d : nil
    }

    func encodeBinary() -> Data {
        var data = Data()
        data.reserveCapacity(12 + width * height * 2)
        data.append(contentsOf: [0x4C, 0x4D, 0x44, 0x50]) // "LMDP"
        var wLE = UInt32(width).littleEndian
        var hLE = UInt32(height).littleEndian
        withUnsafeBytes(of: &wLE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &hLE) { data.append(contentsOf: $0) }
        for d in depthsMeters {
            let mm: UInt16 = (d.isFinite && d > 0.05 && d < 65.0)
                ? UInt16(min(65535.0, max(1.0, (d * 1000.0).rounded())))
                : 0
            var mmLE = mm.littleEndian
            withUnsafeBytes(of: &mmLE) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func decodeBinary(_ data: Data) -> KeyframeDepthMap? {
        guard data.count >= 12, Array(data[0..<4]) == [0x4C, 0x4D, 0x44, 0x50] else { return nil }
        let w = Int(readUInt32LE(data, at: 4))
        let h = Int(readUInt32LE(data, at: 8))
        guard w > 0, h > 0, data.count >= 12 + w * h * 2 else { return nil }
        var depths = [Float](repeating: 0, count: w * h)
        var offset = 12
        for i in 0..<(w * h) {
            var mmLE: UInt16 = 0
            _ = withUnsafeMutableBytes(of: &mmLE) { dst in
                data.copyBytes(to: dst, from: offset..<(offset + 2))
            }
            offset += 2
            let mm = UInt16(littleEndian: mmLE)
            depths[i] = mm > 0 ? Float(mm) * 0.001 : 0
        }
        return KeyframeDepthMap(width: w, height: h, depthsMeters: depths)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        var val: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &val) { dst in
            data.copyBytes(to: dst, from: offset..<(offset + 4))
        }
        return UInt32(littleEndian: val)
    }
}

/// Thread-safe sparse 8x8x8 hashed-brick Truncated Signed Distance Field (TSDF) volume.
/// Fuses swept multi-frame LiDAR depth rays to reconstruct continuous sub-voxel surfaces
/// between individual laser samples, and extracts watertight meshes via Marching Cubes.
final class SparseTSDFVolume: @unchecked Sendable {
    static let blockSize: Int = 8
    static let blockVoxelCount: Int = 512 // 8 * 8 * 8

    struct BlockKey: Hashable {
        let x: Int32
        let y: Int32
        let z: Int32
    }

    final class TSDFBlock {
        var tsdf = [Float](repeating: 1.0, count: SparseTSDFVolume.blockVoxelCount)
        var weight = [Float](repeating: 0.0, count: SparseTSDFVolume.blockVoxelCount)
        var r = [Float](repeating: 0.78, count: SparseTSDFVolume.blockVoxelCount)
        var g = [Float](repeating: 0.80, count: SparseTSDFVolume.blockVoxelCount)
        var b = [Float](repeating: 0.84, count: SparseTSDFVolume.blockVoxelCount)
        var viewMask = [UInt8](repeating: 0, count: SparseTSDFVolume.blockVoxelCount)
        var maxWeight: Float = 0
        var activeVoxels: Int = 0
    }

    let voxelSize: Float
    let truncationDistance: Float
    let maxBlocks: Int

    private let lock = NSLock()
    private var blocks: [BlockKey: TSDFBlock] = [:]

    init(voxelSize: Float = 0.008, truncationMultiplier: Float = 3.0, maxBlocks: Int = 14_000) {
        self.voxelSize = max(0.003, voxelSize)
        self.truncationDistance = max(self.voxelSize * 2.2, self.voxelSize * truncationMultiplier)
        self.maxBlocks = max(64, maxBlocks)
    }

    var activeBlockCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return blocks.count
    }

    var estimatedSurfaceVoxelCount: Int {
        lock.lock()
        let count = blocks.values.reduce(0) { $0 + $1.activeVoxels }
        lock.unlock()
        return count
    }

    func reset() {
        lock.lock()
        blocks.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    /// Integrates a live ARKit LiDAR depth frame (plus optional YCbCr image) into the sparse TSDF volume.
    @discardableResult
    func integrateDepthFrame(
        depthBuffer: CVPixelBuffer,
        confidenceBuffer: CVPixelBuffer?,
        imageBuffer: CVPixelBuffer?,
        cameraTransform: simd_float4x4,
        intrinsics: simd_float3x3,
        imageWidth: Int,
        imageHeight: Int,
        maxDepth: Float,
        pixelStride: Int,
        healRegion: HealRegion? = nil,
        focusCenter: SIMD3<Float>? = nil,
        focusRadius: Float? = nil,
        foregroundMaxDepth: Float? = nil,
        enableFreeSpaceCarving: Bool = false,
        strictEdgeFilter: Bool = false,
        captureColor: Bool = true
    ) -> Int {
        CVPixelBufferLockBaseAddress(depthBuffer, .readOnly)
        if let confidenceBuffer { CVPixelBufferLockBaseAddress(confidenceBuffer, .readOnly) }
        if captureColor, let imageBuffer { CVPixelBufferLockBaseAddress(imageBuffer, .readOnly) }
        defer {
            CVPixelBufferUnlockBaseAddress(depthBuffer, .readOnly)
            if let confidenceBuffer { CVPixelBufferUnlockBaseAddress(confidenceBuffer, .readOnly) }
            if captureColor, let imageBuffer { CVPixelBufferUnlockBaseAddress(imageBuffer, .readOnly) }
        }

        guard let depthBase = CVPixelBufferGetBaseAddress(depthBuffer) else { return 0 }
        let dWidth = CVPixelBufferGetWidth(depthBuffer)
        let dHeight = CVPixelBufferGetHeight(depthBuffer)
        let dStride = CVPixelBufferGetBytesPerRow(depthBuffer)

        let confBase = confidenceBuffer.flatMap { CVPixelBufferGetBaseAddress($0) }
        let cStride = confidenceBuffer.map { CVPixelBufferGetBytesPerRow($0) } ?? 0

        let yBase = (captureColor ? imageBuffer.flatMap { CVPixelBufferGetBaseAddressOfPlane($0, 0) } : nil)
        let cbcrBase = (captureColor ? imageBuffer.flatMap { CVPixelBufferGetBaseAddressOfPlane($0, 1) } : nil)
        let yStride = imageBuffer.map { CVPixelBufferGetBytesPerRowOfPlane($0, 0) } ?? 0
        let cbcrStride = imageBuffer.map { CVPixelBufferGetBytesPerRowOfPlane($0, 1) } ?? 0
        let imgW = max(1, imageWidth)
        let imgH = max(1, imageHeight)

        let scaleX = Float(dWidth) / Float(imgW)
        let scaleY = Float(dHeight) / Float(imgH)
        let fx = intrinsics.columns.0.x * scaleX
        let fy = intrinsics.columns.1.y * scaleY
        let cx = intrinsics.columns.2.x * scaleX
        let cy = intrinsics.columns.2.y * scaleY

        let camPos = SIMD3<Float>(
            cameraTransform.columns.3.x,
            cameraTransform.columns.3.y,
            cameraTransform.columns.3.z
        )
        let stepSize = max(0.002, voxelSize * 0.85)
        let healRadSq = healRegion.map { ($0.radius * 1.15) * ($0.radius * 1.15) }
        let focusRadSq = (focusCenter != nil && focusRadius != nil) ? (focusRadius! * focusRadius!) : nil
        let effectiveMaxDepth = foregroundMaxDepth.map { min(maxDepth, $0) } ?? maxDepth

        lock.lock()
        defer { lock.unlock() }

        var integratedRays = 0
        var lastKey: BlockKey?
        var lastBlock: TSDFBlock?

        let strideStep = max(1, pixelStride)
        for dy in stride(from: 4, to: dHeight - 4, by: strideStep) {
            let depthRow = depthBase.advanced(by: dy * dStride).assumingMemoryBound(to: Float32.self)
            let depthUp = depthBase.advanced(by: (dy - 1) * dStride).assumingMemoryBound(to: Float32.self)
            let depthDn = depthBase.advanced(by: (dy + 1) * dStride).assumingMemoryBound(to: Float32.self)
            let confRow = confBase?.advanced(by: dy * cStride).assumingMemoryBound(to: UInt8.self)

            for dx in stride(from: 4, to: dWidth - 4, by: strideStep) {
                let confLevel: UInt8 = confRow?[dx] ?? 2
                guard confLevel >= 1 else { continue }

                let z = depthRow[dx]
                guard z.isFinite, z > 0.16, z < effectiveMaxDepth else { continue }

                // Flying-pixel depth discontinuity filter (clean silhouettes, zero trailing webs)
                let zL = depthRow[dx - 1]
                let zR = depthRow[dx + 1]
                let zU = depthUp[dx]
                let zD = depthDn[dx]
                let maxJump = strictEdgeFilter ? max(0.028, z * 0.035) : max(0.06, z * 0.055)
                if abs(z - zL) > maxJump || abs(z - zR) > maxJump || abs(z - zU) > maxJump || abs(z - zD) > maxJump {
                    continue
                }

                let xCam = (Float(dx) - cx) * z / fx
                let yCam = -((Float(dy) - cy) * z / fy)
                let camPt = SIMD4<Float>(xCam, yCam, -z, 1.0)
                let worldPt4 = cameraTransform * camPt
                let worldSurface = SIMD3<Float>(worldPt4.x, worldPt4.y, worldPt4.z)

                if let region = healRegion, let rSq = healRadSq {
                    if simd_length_squared(worldSurface - region.center) > rSq {
                        continue
                    }
                }
                if let fc = focusCenter, let fSq = focusRadSq {
                    if simd_length_squared(worldSurface - fc) > fSq {
                        continue
                    }
                }

                var col = SIMD3<Float>(0.78, 0.80, 0.84)
                if let yBase, let cbcrBase {
                    let ix = min(imgW - 1, max(0, Int(Float(dx) / scaleX)))
                    let iy = min(imgH - 1, max(0, Int(Float(dy) / scaleY)))
                    let yVal = Float(yBase.advanced(by: iy * yStride + ix).assumingMemoryBound(to: UInt8.self).pointee) / 255.0
                    let cbcrPtr = cbcrBase.advanced(by: (iy / 2) * cbcrStride + (ix / 2) * 2).assumingMemoryBound(to: UInt8.self)
                    let cb = Float(cbcrPtr[0]) / 255.0 - 0.5
                    let cr = Float(cbcrPtr[1]) / 255.0 - 0.5
                    col = SIMD3<Float>(
                        min(1, max(0, yVal + 1.402 * cr)),
                        min(1, max(0, yVal - 0.344136 * cb - 0.714136 * cr)),
                        min(1, max(0, yVal + 1.772 * cb))
                    )
                }

                let confWeight: Float = (confLevel == 2 ? 1.0 : 0.42) * max(0.25, 1.0 - (z / (maxDepth * 1.25))) * (healRegion != nil ? 1.6 : 1.0)
                let updated = integrateRayUnsafe(
                    camPos: camPos,
                    worldSurface: worldSurface,
                    color: col,
                    rayWeight: confWeight,
                    stepSize: stepSize,
                    enableFreeSpaceCarving: enableFreeSpaceCarving,
                    lastKey: &lastKey,
                    lastBlock: &lastBlock
                )
                if updated { integratedRays += 1 }
            }
        }
        return integratedRays
    }

    /// Pure-Swift depth array integration entry point (used for deterministic unit testing and synthetic fusion).
    @discardableResult
    func integrateSyntheticDepthMap(
        depths: [Float],
        width: Int,
        height: Int,
        cameraTransform: simd_float4x4,
        intrinsics: simd_float3x3,
        color: SIMD3<Float> = SIMD3<Float>(0.8, 0.82, 0.86),
        maxDepth: Float = 5.0,
        focusCenter: SIMD3<Float>? = nil,
        focusRadius: Float? = nil
    ) -> Int {
        guard width > 0, height > 0, depths.count == width * height else { return 0 }
        let fx = intrinsics.columns.0.x
        let fy = intrinsics.columns.1.y
        let cx = intrinsics.columns.2.x
        let cy = intrinsics.columns.2.y

        let camPos = SIMD3<Float>(
            cameraTransform.columns.3.x,
            cameraTransform.columns.3.y,
            cameraTransform.columns.3.z
        )
        let stepSize = max(0.002, voxelSize * 0.85)
        let focusRadSq = (focusCenter != nil && focusRadius != nil) ? (focusRadius! * focusRadius!) : nil

        lock.lock()
        defer { lock.unlock() }

        var count = 0
        var lastKey: BlockKey?
        var lastBlock: TSDFBlock?

        for dy in 0..<height {
            for dx in 0..<width {
                let z = depths[dy * width + dx]
                guard z.isFinite, z > 0.08, z < maxDepth else { continue }
                let xCam = (Float(dx) - cx) * z / fx
                let yCam = -((Float(dy) - cy) * z / fy)
                let world4 = cameraTransform * SIMD4<Float>(xCam, yCam, -z, 1.0)
                let worldSurface = SIMD3<Float>(world4.x, world4.y, world4.z)
                if let fc = focusCenter, let fSq = focusRadSq {
                    if simd_length_squared(worldSurface - fc) > fSq {
                        continue
                    }
                }
                if integrateRayUnsafe(
                    camPos: camPos,
                    worldSurface: worldSurface,
                    color: color,
                    rayWeight: 1.0,
                    stepSize: stepSize,
                    lastKey: &lastKey,
                    lastBlock: &lastBlock
                ) {
                    count += 1
                }
            }
        }
        return count
    }

    /// Queries how thoroughly a world position has been scanned (`0.0` unscanned .. `1.0` multi-angle solid).
    /// Designed to be called cleanly for the live GPU unscanned overlay mask.
    func coverageLevel(at worldPos: SIMD3<Float>) -> Float {
        let gx = Int32(floor(worldPos.x / voxelSize))
        let gy = Int32(floor(worldPos.y / voxelSize))
        let gz = Int32(floor(worldPos.z / voxelSize))

        lock.lock()
        defer { lock.unlock() }

        var bestW: Float = 0
        var bestMask: UInt8 = 0
        // Check 3x3x3 around voxel so slight frame jitter still finds nearby fused surface
        for dz in Int32(-1)...Int32(1) {
            for dy in Int32(-1)...Int32(1) {
                for dx in Int32(-1)...Int32(1) {
                    let vx = gx + dx
                    let vy = gy + dy
                    let vz = gz + dz
                    let bx = floorDiv(vx, 8)
                    let by = floorDiv(vy, 8)
                    let bz = floorDiv(vz, 8)
                    if let blk = blocks[BlockKey(x: bx, y: by, z: bz)] {
                        let lx = positiveMod(vx, 8)
                        let ly = positiveMod(vy, 8)
                        let lz = positiveMod(vz, 8)
                        let idx = lx + 8 * (ly + 8 * lz)
                        let w = blk.weight[idx]
                        if w > bestW {
                            bestW = w
                            bestMask = blk.viewMask[idx]
                        }
                    }
                }
            }
        }

        if bestW <= 0.15 { return 0 }
        // Multi-pass quality score: builds steadily from rough (0.08..0.38) -> medium (0.38..0.72) -> studio (0.72..1.0)
        let weightScore = min(1.0, bestW / 12.0)
        let angleCount = Float(bestMask.nonzeroBitCount)
        let angleScore = min(1.0, angleCount / 3.0)
        return simd_clamp(0.62 * weightScore + 0.38 * angleScore, 0.08, 1.0)
    }

    /// Generates an outWidth x outHeight sensor-aligned quality mask (0 = unscanned .. 255 = studio grade)
    /// plus unscanned/rough/studio fractions and a portrait-screen direction vector guiding toward
    /// unscanned or low-quality spots. Acquires the lock once for minimal overhead.
    func computeCoverageMask(
        depthBuffer: CVPixelBuffer,
        cameraTransform: simd_float4x4,
        intrinsics: simd_float3x3,
        imageWidth: Int,
        imageHeight: Int,
        maxDepth: Float,
        outWidth: Int = 96,
        outHeight: Int = 72
    ) -> (
        bytes: [UInt8],
        unscannedRatio: Float,
        roughRatio: Float,
        studioRatio: Float,
        averageQuality: Float,
        unscannedScreenDir: SIMD2<Float>
    ) {
        let total = outWidth * outHeight
        var mask = [UInt8](repeating: 0, count: total)

        CVPixelBufferLockBaseAddress(depthBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthBuffer, .readOnly) }
        guard let depthBase = CVPixelBufferGetBaseAddress(depthBuffer) else {
            return (mask, 1.0, 0, 0, 0, .zero)
        }

        let dW = CVPixelBufferGetWidth(depthBuffer)
        let dH = CVPixelBufferGetHeight(depthBuffer)
        let dStride = CVPixelBufferGetBytesPerRow(depthBuffer)

        let scaleX = Float(dW) / Float(max(1, imageWidth))
        let scaleY = Float(dH) / Float(max(1, imageHeight))
        let fx = intrinsics.columns.0.x * scaleX
        let fy = intrinsics.columns.1.y * scaleY
        let cx = intrinsics.columns.2.x * scaleX
        let cy = intrinsics.columns.2.y * scaleY

        var validCount = 0
        var unscannedCount = 0
        var roughCount = 0
        var studioCount = 0
        var qualSum: Float = 0
        var dirAccum = SIMD2<Float>.zero
        var dirWeightSum: Float = 0

        lock.lock()
        defer { lock.unlock() }

        let blockSpan = Self.blockSize
        var lastBKey: BlockKey?
        var lastBlock: TSDFBlock?

        for oy in 0..<outHeight {
            let vNorm = (Float(oy) + 0.5) / Float(outHeight)
            let dy = min(dH - 1, max(0, Int(vNorm * Float(dH))))
            let depthRow = depthBase.advanced(by: dy * dStride).assumingMemoryBound(to: Float32.self)

            for ox in 0..<outWidth {
                let uNorm = (Float(ox) + 0.5) / Float(outWidth)
                let dx = min(dW - 1, max(0, Int(uNorm * Float(dW))))
                let z = depthRow[dx]
                guard z.isFinite, z > 0.16, z < maxDepth else { continue }

                validCount += 1
                let xCam = (Float(dx) - cx) * z / fx
                let yCam = -((Float(dy) - cy) * z / fy)
                let world4 = cameraTransform * SIMD4<Float>(xCam, yCam, -z, 1.0)
                let worldPos = SIMD3<Float>(world4.x, world4.y, world4.z)

                let gx = Int32(floor(worldPos.x / voxelSize))
                let gy = Int32(floor(worldPos.y / voxelSize))
                let gz = Int32(floor(worldPos.z / voxelSize))

                var bestW: Float = 0
                var bestViews: UInt8 = 0
                for dz in Int32(-1)...Int32(1) {
                    for dyOff in Int32(-1)...Int32(1) {
                        for dxOff in Int32(-1)...Int32(1) {
                            let vx = gx + dxOff, vy = gy + dyOff, vz = gz + dz
                            let bk = BlockKey(x: floorDiv(vx, blockSpan), y: floorDiv(vy, blockSpan), z: floorDiv(vz, blockSpan))
                            let blk: TSDFBlock?
                            if let lk = lastBKey, lk == bk {
                                blk = lastBlock
                            } else {
                                blk = blocks[bk]
                                lastBKey = bk
                                lastBlock = blk
                            }
                            if let blk {
                                let idx = positiveMod(vx, blockSpan) + 8 * (positiveMod(vy, blockSpan) + 8 * positiveMod(vz, blockSpan))
                                let w = blk.weight[idx]
                                if w > bestW {
                                    bestW = w
                                    bestViews = blk.viewMask[idx]
                                }
                            }
                        }
                    }
                }

                var cov: Float = 0
                if bestW > 0.15 {
                    let wScore = min(1.0, bestW / 12.0)
                    let aScore = min(1.0, Float(bestViews.nonzeroBitCount) / 3.0)
                    cov = simd_clamp(0.62 * wScore + 0.38 * aScore, 0.09, 1.0)
                }
                mask[oy * outWidth + ox] = UInt8(simd_clamp((cov * 255.0).rounded(), 0, 255))
                qualSum += cov

                let screenX = 1.0 - 2.0 * vNorm
                let screenY = 2.0 * uNorm - 1.0
                if cov < 0.08 {
                    unscannedCount += 1
                    dirAccum += SIMD2<Float>(screenX, screenY)
                    dirWeightSum += 1.0
                } else if cov < 0.38 {
                    roughCount += 1
                    dirAccum += SIMD2<Float>(screenX, screenY) * 0.55
                    dirWeightSum += 0.55
                } else if cov >= 0.72 {
                    studioCount += 1
                }
            }
        }

        let denom = Float(max(1, validCount))
        let unscannedRatio = validCount > 0 ? Float(unscannedCount) / denom : 1.0
        let roughRatio = validCount > 0 ? Float(roughCount) / denom : 0
        let studioRatio = validCount > 0 ? Float(studioCount) / denom : 0
        let avgQuality = validCount > 0 ? (qualSum / denom) : 0

        var dir = SIMD2<Float>.zero
        if dirWeightSum > 18.0 && studioRatio < 0.85 {
            let avg = dirAccum / dirWeightSum
            if simd_length(avg) > 0.15 {
                dir = simd_normalize(avg)
            }
        }
        return (mask, unscannedRatio, roughRatio, studioRatio, avgQuality, dir)
    }

    /// Computes a lightweight 2D XZ footprint snapshot for the live corner radar HUD.
    func buildTopDownRadarPoints(maxPoints: Int = 750) -> [SIMD2<Float>] {
        lock.lock()
        let keys = Array(blocks.keys)
        let snapshotBlocks = blocks
        lock.unlock()

        guard !keys.isEmpty else { return [] }
        let strideStep = max(1, keys.count / max(1, maxPoints))
        let blockWorldSpan = voxelSize * Float(Self.blockSize)
        var pts: [SIMD2<Float>] = []
        pts.reserveCapacity(min(keys.count, maxPoints))

        for i in stride(from: 0, to: keys.count, by: strideStep) {
            let k = keys[i]
            if let blk = snapshotBlocks[k], blk.activeVoxels > 4 {
                let cx = (Float(k.x) + 0.5) * blockWorldSpan
                let cz = (Float(k.z) + 0.5) * blockWorldSpan
                pts.append(SIMD2<Float>(cx, cz))
            }
        }
        return pts
    }

    // MARK: - Marching Cubes Surface Extraction

    private struct EdgeKey: Hashable {
        let vx: Int32
        let vy: Int32
        let vz: Int32
        let axis: UInt8 // 0 = +X, 1 = +Y, 2 = +Z
    }

    func extractMesh(minWeight: Float = 1.4, minViews: Int = 1, applyTaubinSmoothing: Bool = true) -> ScanMesh {
        lock.lock()
        let snapshot = blocks
        lock.unlock()

        guard !snapshot.isEmpty else { return ScanMesh() }

        let n = Self.blockSize
        let trunc = truncationDistance
        let minCellWeight = max(0.35, minWeight)

        var vertices: [SIMD3<Float>] = []
        var colors: [SIMD3<Float>] = []
        var confidences: [Float] = []
        var triangles: [SIMD3<UInt32>] = []
        var edgeCache: [EdgeKey: UInt32] = [:]

        @inline(__always)
        func directSample(_ vx: Int32, _ vy: Int32, _ vz: Int32) -> (tsdf: Float, weight: Float, color: SIMD3<Float>, views: UInt8)? {
            let bx = floorDiv(vx, n)
            let by = floorDiv(vy, n)
            let bz = floorDiv(vz, n)
            guard let blk = snapshot[BlockKey(x: bx, y: by, z: bz)] else { return nil }
            let lx = positiveMod(vx, n)
            let ly = positiveMod(vy, n)
            let lz = positiveMod(vz, n)
            let idx = lx + 8 * (ly + 8 * lz)
            let w = blk.weight[idx]
            guard w > 0.001 else { return nil }
            return (blk.tsdf[idx], w, SIMD3<Float>(blk.r[idx], blk.g[idx], blk.b[idx]), blk.viewMask[idx])
        }

        @inline(__always)
        func sampleVoxel(_ vx: Int32, _ vy: Int32, _ vz: Int32) -> (tsdf: Float, weight: Float, color: SIMD3<Float>, views: UInt8)? {
            if let direct = directSample(vx, vy, vz) {
                return direct
            }
            // Bridge single-voxel grazing-angle gaps using observed 6-connected neighbors
            var sumT: Float = 0
            var sumCol = SIMD3<Float>.zero
            var views: UInt8 = 0
            var hits = 0
            let offsets: [(Int32, Int32, Int32)] = [
                (1, 0, 0), (-1, 0, 0), (0, 1, 0), (0, -1, 0), (0, 0, 1), (0, 0, -1)
            ]
            for (dx, dy, dz) in offsets {
                if let nb = directSample(vx + dx, vy + dy, vz + dz), nb.weight > 0.30 {
                    sumT += nb.tsdf
                    sumCol += nb.color
                    views |= nb.views
                    hits += 1
                }
            }
            guard hits >= 3 else { return nil }
            let inv = 1.0 / Float(hits)
            return (sumT * inv, 0.65, sumCol * inv, views)
        }

        func makeEdgeKey(x0: Int32, y0: Int32, z0: Int32, x1: Int32, y1: Int32, z1: Int32) -> EdgeKey {
            if x0 != x1 {
                return EdgeKey(vx: min(x0, x1), vy: y0, vz: z0, axis: 0)
            } else if y0 != y1 {
                return EdgeKey(vx: x0, vy: min(y0, y1), vz: z0, axis: 1)
            } else {
                return EdgeKey(vx: x0, vy: y0, vz: min(z0, z1), axis: 2)
            }
        }

        for (bKey, blk) in snapshot {
            guard blk.maxWeight >= minCellWeight else { continue }
            let baseX = bKey.x * Int32(n)
            let baseY = bKey.y * Int32(n)
            let baseZ = bKey.z * Int32(n)

            for lz in 0..<n {
                for ly in 0..<n {
                    for lx in 0..<n {
                        let gx = baseX + Int32(lx)
                        let gy = baseY + Int32(ly)
                        let gz = baseZ + Int32(lz)

                        var cornerTSDF = [Float](repeating: 1.0, count: 8)
                        var cornerCol = [SIMD3<Float>](repeating: SIMD3<Float>(0.78, 0.80, 0.84), count: 8)
                        var cornerW = [Float](repeating: 0, count: 8)
                        var cornerViews: UInt8 = 0
                        var allObserved = true
                        var maxCornerWeight: Float = 0

                        for c in 0..<8 {
                            let off = MarchingCubesTables.cornerOffsets[c]
                            guard let sample = sampleVoxel(gx + off.x, gy + off.y, gz + off.z) else {
                                allObserved = false
                                break
                            }
                            cornerTSDF[c] = sample.tsdf
                            cornerCol[c] = sample.color
                            cornerW[c] = sample.weight
                            cornerViews |= sample.views
                            maxCornerWeight = max(maxCornerWeight, sample.weight)
                        }
                        guard allObserved, maxCornerWeight >= minCellWeight else { continue }
                        if minViews > 1 && cornerViews.nonzeroBitCount < minViews { continue }

                        var cubeIndex = 0
                        for c in 0..<8 {
                            if cornerTSDF[c] < 0.0 {
                                cubeIndex |= (1 << c)
                            }
                        }

                        let edgeMask = MarchingCubesTables.edgeTable[cubeIndex]
                        guard edgeMask != 0 else { continue }

                        var edgeVertIndices = [UInt32](repeating: 0, count: 12)
                        for e in 0..<12 where (edgeMask & (1 << e)) != 0 {
                            let (c0, c1) = MarchingCubesTables.edgeVertexPairs[e]
                            let o0 = MarchingCubesTables.cornerOffsets[c0]
                            let o1 = MarchingCubesTables.cornerOffsets[c1]
                            let eKey = makeEdgeKey(
                                x0: gx + o0.x, y0: gy + o0.y, z0: gz + o0.z,
                                x1: gx + o1.x, y1: gy + o1.y, z1: gz + o1.z
                            )

                            if let existing = edgeCache[eKey] {
                                edgeVertIndices[e] = existing
                            } else {
                                let v0 = cornerTSDF[c0]
                                let v1 = cornerTSDF[c1]
                                let denom = v1 - v0
                                let t: Float = abs(denom) > 1e-6 ? simd_clamp(-v0 / denom, 0.0, 1.0) : 0.5

                                let p0 = SIMD3<Float>(Float(gx + o0.x), Float(gy + o0.y), Float(gz + o0.z)) * voxelSize
                                let p1 = SIMD3<Float>(Float(gx + o1.x), Float(gy + o1.y), Float(gz + o1.z)) * voxelSize
                                let pos = simd_mix(p0, p1, SIMD3<Float>(repeating: t))
                                let col = simd_mix(cornerCol[c0], cornerCol[c1], SIMD3<Float>(repeating: t))
                                let avgW = 0.5 * (cornerW[c0] + cornerW[c1])
                                let viewDiversity = Float(cornerViews.nonzeroBitCount) / 3.0
                                let conf = simd_clamp(0.65 * min(1.0, avgW / 5.0) + 0.35 * min(1.0, viewDiversity), 0.15, 1.0)

                                let newIdx = UInt32(vertices.count)
                                vertices.append(pos)
                                colors.append(simd_clamp(col, .zero, SIMD3<Float>(repeating: 1)))
                                confidences.append(conf)
                                edgeCache[eKey] = newIdx
                                edgeVertIndices[e] = newIdx
                            }
                        }

                        let triEntry = MarchingCubesTables.triTable[cubeIndex]
                        var k = 0
                        while k + 2 < triEntry.count {
                            let e0 = Int(triEntry[k])
                            if e0 < 0 { break }
                            let e1 = Int(triEntry[k + 1])
                            let e2 = Int(triEntry[k + 2])
                            let a = edgeVertIndices[e0]
                            let b = edgeVertIndices[e1]
                            let c = edgeVertIndices[e2]
                            if a != b, b != c, a != c {
                                triangles.append(SIMD3<UInt32>(a, b, c))
                            }
                            k += 3
                        }
                    }
                }
            }
        }

        _ = trunc
        var mesh = ScanMesh(
            vertices: vertices,
            normals: [],
            colors: colors,
            triangles: triangles,
            faceClassifications: Array(repeating: MeshSemanticClass.none.rawValue, count: triangles.count),
            vertexConfidences: confidences,
            vertexIsHealed: Array(repeating: false, count: vertices.count)
        )

        if applyTaubinSmoothing && !mesh.isEmpty {
            applyTaubinFairing(mesh: &mesh, iterations: 2)
        }
        mesh.recomputeVertexNormals()
        return mesh
    }

    // MARK: - Private Helpers

    @discardableResult
    private func integrateRayUnsafe(
        camPos: SIMD3<Float>,
        worldSurface: SIMD3<Float>,
        color: SIMD3<Float>,
        rayWeight: Float,
        stepSize: Float,
        enableFreeSpaceCarving: Bool = false,
        lastKey: inout BlockKey?,
        lastBlock: inout TSDFBlock?
    ) -> Bool {
        let delta = worldSurface - camPos
        let dist = simd_length(delta)
        guard dist > 0.08 else { return false }
        let dir = delta / dist
        let viewBit = cardinalViewBit(fromSurfaceToCam: -dir)

        let tStart = max(0.05, dist - truncationDistance)
        let tEnd = dist + truncationDistance
        let blockSpan = Self.blockSize
        var hitAny = false

        @inline(__always)
        func stampLattice(vx: Int32, vy: Int32, vz: Int32, weight: Float) {
            let latticePos = SIMD3<Float>(Float(vx), Float(vy), Float(vz)) * voxelSize
            let sdf = dist - simd_dot(latticePos - camPos, dir)
            guard abs(sdf) <= truncationDistance else { return }
            let tsdf = simd_clamp(sdf / truncationDistance, -1.0, 1.0)

            let bx = floorDiv(vx, blockSpan)
            let by = floorDiv(vy, blockSpan)
            let bz = floorDiv(vz, blockSpan)
            let bKey = BlockKey(x: bx, y: by, z: bz)

            let block: TSDFBlock
            if let cachedKey = lastKey, cachedKey == bKey, let cached = lastBlock {
                block = cached
            } else if let existing = blocks[bKey] {
                block = existing
                lastKey = bKey
                lastBlock = existing
            } else if blocks.count < maxBlocks {
                let created = TSDFBlock()
                blocks[bKey] = created
                block = created
                lastKey = bKey
                lastBlock = created
            } else {
                return
            }

            let lx = positiveMod(vx, blockSpan)
            let ly = positiveMod(vy, blockSpan)
            let lz = positiveMod(vz, blockSpan)
            let idx = lx + 8 * (ly + 8 * lz)

            let prevW = block.weight[idx]
            let newW = min(64.0, prevW + weight)
            if prevW <= 0.0001 {
                block.tsdf[idx] = tsdf
                block.r[idx] = color.x
                block.g[idx] = color.y
                block.b[idx] = color.z
                block.activeVoxels += 1
            } else {
                let invSum = 1.0 / (prevW + weight)
                block.tsdf[idx] = (block.tsdf[idx] * prevW + tsdf * weight) * invSum
                if abs(sdf) <= voxelSize * 1.6 {
                    block.r[idx] = (block.r[idx] * prevW + color.x * weight) * invSum
                    block.g[idx] = (block.g[idx] * prevW + color.y * weight) * invSum
                    block.b[idx] = (block.b[idx] * prevW + color.z * weight) * invSum
                }
            }
            block.weight[idx] = newW
            block.viewMask[idx] |= viewBit
            if newW > block.maxWeight { block.maxWeight = newW }
            hitAny = true
        }

        var prevVX: Int32 = Int32.min
        var prevVY: Int32 = Int32.min
        var prevVZ: Int32 = Int32.min

        var t = tStart
        while t <= tEnd {
            let samplePos = camPos + dir * t
            let vx = Int32((samplePos.x / voxelSize).rounded())
            let vy = Int32((samplePos.y / voxelSize).rounded())
            let vz = Int32((samplePos.z / voxelSize).rounded())

            if vx != prevVX || vy != prevVY || vz != prevVZ {
                prevVX = vx; prevVY = vy; prevVZ = vz
                stampLattice(vx: vx, vy: vy, vz: vz, weight: rayWeight)

                let neighborW = rayWeight * 0.40
                stampLattice(vx: vx + 1, vy: vy, vz: vz, weight: neighborW)
                stampLattice(vx: vx - 1, vy: vy, vz: vz, weight: neighborW)
                stampLattice(vx: vx, vy: vy + 1, vz: vz, weight: neighborW)
                stampLattice(vx: vx, vy: vy - 1, vz: vz, weight: neighborW)
                stampLattice(vx: vx, vy: vy, vz: vz + 1, weight: neighborW)
                stampLattice(vx: vx, vy: vy, vz: vz - 1, weight: neighborW)
            }
            t += stepSize
        }

        // Gently carve existing voxels seen along clear free-space in front of the surface
        if enableFreeSpaceCarving && tStart > 0.22 {
            let carveEnd = tStart - voxelSize * 1.1
            let carveStart = max(0.16, dist - truncationDistance * 3.2)
            let carveStep = max(voxelSize * 1.6, (carveEnd - carveStart) / 3.0)
            let carveW = rayWeight * 0.18
            var ct = carveStart
            while ct < carveEnd {
                let p = camPos + dir * ct
                let vx = Int32((p.x / voxelSize).rounded())
                let vy = Int32((p.y / voxelSize).rounded())
                let vz = Int32((p.z / voxelSize).rounded())
                let bk = BlockKey(x: floorDiv(vx, blockSpan), y: floorDiv(vy, blockSpan), z: floorDiv(vz, blockSpan))
                if let blk = blocks[bk] {
                    let idx = positiveMod(vx, blockSpan) + 8 * (positiveMod(vy, blockSpan) + 8 * positiveMod(vz, blockSpan))
                    let prevW = blk.weight[idx]
                    if prevW > 0.05 {
                        blk.tsdf[idx] = (blk.tsdf[idx] * prevW + carveW) / (prevW + carveW)
                        blk.weight[idx] = min(64.0, prevW + carveW)
                    }
                }
                ct += carveStep
            }
        }
        return hitAny
    }

    private func cardinalViewBit(fromSurfaceToCam d: SIMD3<Float>) -> UInt8 {
        let ax = abs(d.x), ay = abs(d.y), az = abs(d.z)
        if ax >= ay && ax >= az {
            return d.x >= 0 ? (1 << 0) : (1 << 1)
        } else if ay >= ax && ay >= az {
            return d.y >= 0 ? (1 << 2) : (1 << 3)
        } else {
            return d.z >= 0 ? (1 << 4) : (1 << 5)
        }
    }

    @inline(__always)
    private func floorDiv(_ a: Int32, _ b: Int) -> Int32 {
        let bi = Int32(b)
        return a >= 0 ? (a / bi) : ((a - bi + 1) / bi)
    }

    @inline(__always)
    private func positiveMod(_ a: Int32, _ b: Int) -> Int {
        let bi = Int32(b)
        let r = a % bi
        return Int(r >= 0 ? r : r + bi)
    }

    /// Non-shrinking Taubin λ/μ Laplacian fairing removes staircase discretization without shrinking geometry.
    private func applyTaubinFairing(mesh: inout ScanMesh, iterations: Int) {
        let count = mesh.vertices.count
        guard count > 0, !mesh.triangles.isEmpty else { return }

        var neighbors = [Set<UInt32>](repeating: [], count: count)
        for tri in mesh.triangles {
            let a = Int(tri.x), b = Int(tri.y), c = Int(tri.z)
            guard a < count, b < count, c < count else { continue }
            neighbors[a].insert(tri.y); neighbors[a].insert(tri.z)
            neighbors[b].insert(tri.x); neighbors[b].insert(tri.z)
            neighbors[c].insert(tri.x); neighbors[c].insert(tri.y)
        }

        let adj = neighbors.map { Array($0) }
        let lambda: Float = 0.35
        let mu: Float = -0.37

        func laplacianStep(_ verts: [SIMD3<Float>], factor: Float) -> [SIMD3<Float>] {
            var next = verts
            for i in 0..<count {
                let ring = adj[i]
                guard !ring.isEmpty else { continue }
                var avg = SIMD3<Float>.zero
                for nIdx in ring { avg += verts[Int(nIdx)] }
                avg /= Float(ring.count)
                next[i] = verts[i] + factor * (avg - verts[i])
            }
            return next
        }

        var current = mesh.vertices
        for _ in 0..<iterations {
            current = laplacianStep(current, factor: lambda)
            current = laplacianStep(current, factor: mu)
        }
        mesh.vertices = current
    }
}
