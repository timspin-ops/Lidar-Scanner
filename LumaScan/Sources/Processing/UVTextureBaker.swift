import CoreGraphics
import Foundation
import simd
import UIKit

struct BakedTextureResult {
    let mesh: ScanMesh
    let textureJPEG: Data?
}

/// Unwraps a 3D ScanMesh into connected planar UV charts packed into [0, 1]^2,
/// then bakes an occlusion-aware 2K RGB texture atlas from sharp camera keyframes.
enum UVTextureBaker {
    private struct UndirectedEdge: Hashable {
        let a: UInt32
        let b: UInt32
        init(_ u: UInt32, _ v: UInt32) {
            if u < v { a = u; b = v } else { a = v; b = u }
        }
    }

    private struct LoadedKeyframe {
        let record: KeyframeRecord
        let viewMatrix: simd_float4x4
        let intrinsics: simd_float3x3
        let cameraPos: SIMD3<Float>
        let rgbaBytes: [UInt8]
        let width: Int
        let height: Int
        let depthMap: KeyframeDepthMap?
    }

    private struct ChartData {
        var faceIndices: [Int]
        var normal: SIMD3<Float>
        var tangentU: SIMD3<Float>
        var tangentV: SIMD3<Float>
        var projectedByVert: [Int: SIMD2<Float>]
        var min2D: SIMD2<Float>
        var max2D: SIMD2<Float>
        var widthMeters: Float
        var heightMeters: Float
        var atlasOrigin: SIMD2<Float> = .zero
        var atlasSize: SIMD2<Float> = .zero
    }

    static func unwrapAndBake(
        mesh: ScanMesh,
        keyframes: [KeyframeRecord],
        imagesByID: [UUID: CGImage],
        depthMapsByID: [UUID: KeyframeDepthMap],
        fallbackCloud: PointCloudData,
        atlasSize: Int = 2048,
        isDarkScan: Bool = false
    ) -> BakedTextureResult {
        var m = mesh
        m.ensureConsistentAttributes()
        guard !m.isEmpty else {
            return BakedTextureResult(mesh: m, textureJPEG: nil)
        }

        // 1. Unwrap connected planar charts & pack UVs into [0, 1]^2
        var unwrapped = unwrapPlanarCharts(mesh: m, atlasSize: atlasSize)
        unwrapped.recomputeVertexNormals()

        // 2. Dark scans get studio AO / curvature clay shading instead of noisy dark frames
        if isDarkScan || keyframes.isEmpty || imagesByID.isEmpty {
            applyStudioClayShading(&unwrapped)
            return BakedTextureResult(mesh: unwrapped, textureJPEG: nil)
        }

        let loadedFrames: [LoadedKeyframe] = keyframes.compactMap { kf in
            guard let cg = imagesByID[kf.id],
                  let rgba = extractRGBABytes(from: cg, maxDimension: 1440) else {
                return nil
            }
            let camToWorld = kf.simdTransform
            let camPos = SIMD3<Float>(camToWorld.columns.3.x, camToWorld.columns.3.y, camToWorld.columns.3.z)
            return LoadedKeyframe(
                record: kf,
                viewMatrix: camToWorld.inverse,
                intrinsics: kf.simdIntrinsics,
                cameraPos: camPos,
                rgbaBytes: rgba.bytes,
                width: rgba.width,
                height: rgba.height,
                depthMap: depthMapsByID[kf.id]
            )
        }

        guard !loadedFrames.isEmpty else {
            applyStudioClayShading(&unwrapped)
            return BakedTextureResult(mesh: unwrapped, textureJPEG: nil)
        }

        // Also update vertex colors cleanly as fallback / OBJ backup
        MeshTexturer.colorizeMesh(
            &unwrapped,
            keyframes: keyframes,
            imagesByID: imagesByID,
            depthMapsByID: depthMapsByID,
            fallbackCloud: fallbackCloud
        )

        // 3. Allocate RGBA atlas buffer (initialized to sentinel alpha=0 so we know unfilled texels)
        let size = max(512, min(2048, atlasSize))
        var atlas = [UInt8](repeating: 0, count: size * size * 4)

        // 4. Rasterize each triangle into the atlas & sample sharpest occlusion-verified keyframes
        let vCount = unwrapped.vertices.count
        for tri in unwrapped.triangles {
            let i0 = Int(tri.x), i1 = Int(tri.y), i2 = Int(tri.z)
            guard i0 < vCount, i1 < vCount, i2 < vCount else { continue }

            let p0 = unwrapped.vertices[i0], p1 = unwrapped.vertices[i1], p2 = unwrapped.vertices[i2]
            let n0 = unwrapped.normals[i0], n1 = unwrapped.normals[i1], n2 = unwrapped.normals[i2]
            let c0 = unwrapped.colors[i0], c1 = unwrapped.colors[i1], c2 = unwrapped.colors[i2]
            let uv0 = unwrapped.uvs[i0], uv1 = unwrapped.uvs[i1], uv2 = unwrapped.uvs[i2]

            let faceCenter = (p0 + p1 + p2) / 3.0
            let faceNormal = simd_normalize(n0 + n1 + n2)

            // Shortlist up to 5 best keyframes for this triangle
            var candidates: [(kfIdx: Int, score: Float)] = []
            for (kfIdx, kf) in loadedFrames.enumerated() {
                let toCam = kf.cameraPos - faceCenter
                let dist = simd_length(toCam)
                guard dist > 0.12, dist < 5.5 else { continue }
                let facing = simd_dot(faceNormal, toCam / dist)
                guard facing > 0.12 else { continue }

                let cam4 = kf.viewMatrix * SIMD4<Float>(faceCenter.x, faceCenter.y, faceCenter.z, 1.0)
                let depth = -cam4.z
                guard depth > 0.12 else { continue }

                let fx = kf.intrinsics.columns.0.x
                let fy = kf.intrinsics.columns.1.y
                let cx = kf.intrinsics.columns.2.x
                let cy = kf.intrinsics.columns.2.y
                let sX = Float(kf.width) / Float(max(1, kf.record.imageWidth))
                let sY = Float(kf.height) / Float(max(1, kf.record.imageHeight))
                let u = (cam4.x / depth) * fx * sX + cx * sX
                let v = (-cam4.y / depth) * fy * sY + cy * sY
                guard u >= -40, u < Float(kf.width + 40), v >= -40, v < Float(kf.height + 40) else { continue }

                let sharp = min(2.0, max(0.35, kf.record.sharpnessScore / 22.0))
                let score = (facing * facing * facing) * sharp / (0.25 + dist)
                candidates.append((kfIdx, score))
            }
            if candidates.count > 5 {
                candidates.sort { $0.score > $1.score }
                candidates.removeSubrange(5..<candidates.count)
            }

            // Atlas bounding box in pixel coords
            let sx0 = uv0.x * Float(size), sy0 = uv0.y * Float(size)
            let sx1 = uv1.x * Float(size), sy1 = uv1.y * Float(size)
            let sx2 = uv2.x * Float(size), sy2 = uv2.y * Float(size)

            let minPx = max(0, Int(floor(min(sx0, min(sx1, sx2)))) - 1)
            let maxPx = min(size - 1, Int(ceil(max(sx0, max(sx1, sx2)))) + 1)
            let minPy = max(0, Int(floor(min(sy0, min(sy1, sy2)))) - 1)
            let maxPy = min(size - 1, Int(ceil(max(sy0, max(sy1, sy2)))) + 1)

            let denom = (sy1 - sy2) * (sx0 - sx2) + (sx2 - sx1) * (sy0 - sy2)
            guard abs(denom) > 1e-5 else { continue }
            let invDenom = 1.0 / denom

            for py in minPy...maxPy {
                let y = Float(py) + 0.5
                for px in minPx...maxPx {
                    let x = Float(px) + 0.5
                    let w0 = ((sy1 - sy2) * (x - sx2) + (sx2 - sx1) * (y - sy2)) * invDenom
                    let w1 = ((sy2 - sy0) * (x - sx2) + (sx0 - sx2) * (y - sy2)) * invDenom
                    let w2 = 1.0 - w0 - w1
                    guard w0 >= -0.02, w1 >= -0.02, w2 >= -0.02 else { continue }

                    let cw0 = max(0, w0), cw1 = max(0, w1), cw2 = max(0, w2)
                    let sumW = cw0 + cw1 + cw2
                    guard sumW > 1e-6 else { continue }
                    let bw0 = cw0 / sumW, bw1 = cw1 / sumW, bw2 = cw2 / sumW

                    let worldPos = p0 * bw0 + p1 * bw1 + p2 * bw2
                    let worldNorm = simd_normalize(n0 * bw0 + n1 * bw1 + n2 * bw2)

                    var bestCol1 = SIMD3<Float>.zero
                    var bestW1: Float = 0
                    var bestCol2 = SIMD3<Float>.zero
                    var bestW2: Float = 0

                    for cand in candidates {
                        let kf = loadedFrames[cand.kfIdx]
                        let cam4 = kf.viewMatrix * SIMD4<Float>(worldPos.x, worldPos.y, worldPos.z, 1.0)
                        let depth = -cam4.z
                        guard depth > 0.12 else { continue }

                        let toCam = kf.cameraPos - worldPos
                        let dist = simd_length(toCam)
                        let facing = simd_dot(worldNorm, toCam / max(1e-5, dist))
                        guard facing > 0.12 else { continue }

                        let fx = kf.intrinsics.columns.0.x
                        let fy = kf.intrinsics.columns.1.y
                        let cx = kf.intrinsics.columns.2.x
                        let cy = kf.intrinsics.columns.2.y
                        let sX = Float(kf.width) / Float(max(1, kf.record.imageWidth))
                        let sY = Float(kf.height) / Float(max(1, kf.record.imageHeight))
                        let u = (cam4.x / depth) * fx * sX + cx * sX
                        let v = (-cam4.y / depth) * fy * sY + cy * sY

                        let ix = Int(u.rounded())
                        let iy = Int(v.rounded())
                        guard ix >= 1, ix < kf.width - 1, iy >= 1, iy < kf.height - 1 else { continue }

                        // Depth-map occlusion check eliminates back-face bleed-through
                        if let dMap = kf.depthMap {
                            if let measuredD = dMap.sampleBilinear(u: u / Float(kf.width), v: v / Float(kf.height)) {
                                if depth > measuredD + 0.065 {
                                    continue
                                }
                            }
                        }

                        let nx = (u / Float(kf.width)) - 0.5
                        let ny = (v / Float(kf.height)) - 0.5
                        let centerWeight = max(0.15, 1.0 - 1.35 * sqrt(nx * nx + ny * ny))
                        let sharp = min(2.0, max(0.4, kf.record.sharpnessScore / 22.0))
                        let w = (facing * facing * facing) * centerWeight * sharp / (0.25 + dist)

                        let sampleCol = bilinearSampleRGB(bytes: kf.rgbaBytes, width: kf.width, height: kf.height, u: u, v: v)
                        if w > bestW1 {
                            bestW2 = bestW1; bestCol2 = bestCol1
                            bestW1 = w; bestCol1 = sampleCol
                        } else if w > bestW2 {
                            bestW2 = w; bestCol2 = sampleCol
                        }
                    }

                    let finalRGB: SIMD3<Float>
                    if bestW1 > 0.001 {
                        if bestW2 > bestW1 * 0.35 {
                            finalRGB = (bestCol1 * bestW1 + bestCol2 * bestW2) / (bestW1 + bestW2)
                        } else {
                            finalRGB = bestCol1
                        }
                    } else {
                        finalRGB = c0 * bw0 + c1 * bw1 + c2 * bw2
                    }

                    let outIdx = (py * size + px) * 4
                    atlas[outIdx] = UInt8(simd_clamp(finalRGB.x * 255.0, 0, 255))
                    atlas[outIdx + 1] = UInt8(simd_clamp(finalRGB.y * 255.0, 0, 255))
                    atlas[outIdx + 2] = UInt8(simd_clamp(finalRGB.z * 255.0, 0, 255))
                    atlas[outIdx + 3] = 255
                }
            }
        }

        // 5. Dilate filled pixels outward by 3px to prevent mipmap/bilinear gutter seams
        dilateAtlasGutters(&atlas, size: size, radius: 3)

        let jpeg = encodeAtlasJPEG(rgba: &atlas, size: size)
        return BakedTextureResult(mesh: unwrapped, textureJPEG: jpeg)
    }

    // MARK: - Planar Chart Unwrapping & Shelf Packing

    static func unwrapPlanarCharts(mesh: ScanMesh, atlasSize: Int = 2048) -> ScanMesh {
        var m = mesh
        m.ensureConsistentAttributes()
        let tCount = m.triangles.count
        guard tCount > 0 else { return m }

        var faceNormals = [SIMD3<Float>](repeating: SIMD3<Float>(0, 1, 0), count: tCount)
        var edgeFaces: [UndirectedEdge: [Int]] = [:]
        edgeFaces.reserveCapacity(tCount * 2)

        for fi in 0..<tCount {
            let tri = m.triangles[fi]
            let p0 = m.vertices[Int(tri.x)], p1 = m.vertices[Int(tri.y)], p2 = m.vertices[Int(tri.z)]
            let cr = simd_cross(p1 - p0, p2 - p0)
            let len = simd_length(cr)
            faceNormals[fi] = len > 1e-8 ? (cr / len) : SIMD3<Float>(0, 1, 0)
            edgeFaces[UndirectedEdge(tri.x, tri.y), default: []].append(fi)
            edgeFaces[UndirectedEdge(tri.y, tri.z), default: []].append(fi)
            edgeFaces[UndirectedEdge(tri.z, tri.x), default: []].append(fi)
        }

        var faceAdj = [[Int]](repeating: [], count: tCount)
        for faces in edgeFaces.values where faces.count >= 2 {
            for i in 0..<faces.count {
                for j in (i + 1)..<faces.count {
                    faceAdj[faces[i]].append(faces[j])
                    faceAdj[faces[j]].append(faces[i])
                }
            }
        }

        // Partition connected nearly-planar face patches
        let cosThreshold: Float = 0.62 // ~51 deg max divergence inside one chart
        var visited = Array(repeating: false, count: tCount)
        var charts: [ChartData] = []

        for seedFace in 0..<tCount where !visited[seedFace] {
            visited[seedFace] = true
            let seedN = faceNormals[seedFace]
            var queue = [seedFace]
            var chartFaces: [Int] = []
            var avgN = seedN

            var head = 0
            while head < queue.count {
                let curr = queue[head]
                head += 1
                chartFaces.append(curr)
                if chartFaces.count >= 4500 { break }
                for nb in faceAdj[curr] where !visited[nb] {
                    if simd_dot(faceNormals[nb], seedN) >= cosThreshold {
                        visited[nb] = true
                        queue.append(nb)
                        avgN += faceNormals[nb]
                    }
                }
            }

            let normLen = simd_length(avgN)
            let n = normLen > 1e-6 ? (avgN / normLen) : seedN
            let refUp = abs(n.y) < 0.85 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
            let tU = simd_normalize(simd_cross(refUp, n))
            let tV = simd_normalize(simd_cross(n, tU))

            var projected: [Int: SIMD2<Float>] = [:]
            var minP = SIMD2<Float>(Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude)
            var maxP = SIMD2<Float>(-Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude)

            for fi in chartFaces {
                let tri = m.triangles[fi]
                for vi in [Int(tri.x), Int(tri.y), Int(tri.z)] {
                    if projected[vi] == nil {
                        let p = m.vertices[vi]
                        let uv2 = SIMD2<Float>(simd_dot(p, tU), simd_dot(p, tV))
                        projected[vi] = uv2
                        minP = simd_min(minP, uv2)
                        maxP = simd_max(maxP, uv2)
                    }
                }
            }

            let w = max(0.002, maxP.x - minP.x)
            let h = max(0.002, maxP.y - minP.y)
            charts.append(ChartData(
                faceIndices: chartFaces,
                normal: n,
                tangentU: tU,
                tangentV: tV,
                projectedByVert: projected,
                min2D: minP,
                max2D: maxP,
                widthMeters: w,
                heightMeters: h
            ))
        }

        // Shelf-pack charts into [0, 1]^2 with 4px gutter margin
        let gutterUV = Float(max(4, atlasSize / 350)) / Float(max(512, atlasSize))
        charts.sort { $0.heightMeters > $1.heightMeters }

        let totalAreaMeters = charts.reduce(Float(0)) { $0 + ($1.widthMeters * $1.heightMeters) }
        var scaleMetersToUV = sqrt(0.55 / max(1e-5, totalAreaMeters))

        for _ in 0..<12 {
            var curX = gutterUV
            var curY = gutterUV
            var rowH: Float = 0
            var fits = true

            for i in 0..<charts.count {
                let w = charts[i].widthMeters * scaleMetersToUV
                let h = charts[i].heightMeters * scaleMetersToUV
                if w > 1.0 - 2 * gutterUV || h > 1.0 - 2 * gutterUV {
                    fits = false
                    break
                }
                if curX + w + gutterUV > 1.0 {
                    curX = gutterUV
                    curY += rowH + gutterUV
                    rowH = 0
                }
                if curY + h + gutterUV > 1.0 {
                    fits = false
                    break
                }
                charts[i].atlasOrigin = SIMD2<Float>(curX, curY)
                charts[i].atlasSize = SIMD2<Float>(w, h)
                curX += w + gutterUV
                rowH = max(rowH, h)
            }

            if fits { break }
            scaleMetersToUV *= 0.84
        }

        // Duplicate boundary vertices per chart to create clean seam-free UV vertices
        var newVerts: [SIMD3<Float>] = []
        var newNorms: [SIMD3<Float>] = []
        var newCols: [SIMD3<Float>] = []
        var newUVs: [SIMD2<Float>] = []
        var newConf: [Float] = []
        var newHealed: [Bool] = []
        var newTris: [SIMD3<UInt32>] = []
        var newClasses: [UInt8] = []

        newVerts.reserveCapacity(m.vertices.count + charts.count * 8)
        newTris.reserveCapacity(tCount)

        for chart in charts {
            var localVertMap: [Int: UInt32] = [:]
            for fi in chart.faceIndices {
                let tri = m.triangles[fi]
                let oldIndices = [Int(tri.x), Int(tri.y), Int(tri.z)]
                var mapped: [UInt32] = []
                mapped.reserveCapacity(3)

                for vi in oldIndices {
                    if let existing = localVertMap[vi] {
                        mapped.append(existing)
                    } else {
                        let nextIdx = UInt32(newVerts.count)
                        localVertMap[vi] = nextIdx
                        newVerts.append(m.vertices[vi])
                        newNorms.append(m.normals[vi])
                        newCols.append(m.colors[vi])
                        newConf.append(m.vertexConfidences[vi])
                        newHealed.append(m.vertexIsHealed[vi])

                        let p2 = chart.projectedByVert[vi] ?? chart.min2D
                        let localU = ((p2.x - chart.min2D.x) / chart.widthMeters) * chart.atlasSize.x
                        let localV = ((p2.y - chart.min2D.y) / chart.heightMeters) * chart.atlasSize.y
                        let uv = SIMD2<Float>(
                            simd_clamp(chart.atlasOrigin.x + localU, 0.001, 0.999),
                            simd_clamp(chart.atlasOrigin.y + localV, 0.001, 0.999)
                        )
                        newUVs.append(uv)
                        mapped.append(nextIdx)
                    }
                }
                if mapped[0] != mapped[1], mapped[1] != mapped[2], mapped[0] != mapped[2] {
                    newTris.append(SIMD3<UInt32>(mapped[0], mapped[1], mapped[2]))
                    newClasses.append(fi < m.faceClassifications.count ? m.faceClassifications[fi] : 0)
                }
            }
        }

        return ScanMesh(
            vertices: newVerts,
            normals: newNorms,
            colors: newCols,
            uvs: newUVs,
            triangles: newTris,
            faceClassifications: newClasses,
            vertexConfidences: newConf,
            vertexIsHealed: newHealed
        )
    }

    // MARK: - Helpers

    private static func applyStudioClayShading(_ mesh: inout ScanMesh) {
        mesh.ensureConsistentAttributes()
        let vCount = mesh.vertices.count
        var sums = [SIMD3<Float>](repeating: .zero, count: vCount)
        var counts = [Int](repeating: 0, count: vCount)
        for tri in mesh.triangles {
            let a = Int(tri.x), b = Int(tri.y), c = Int(tri.z)
            sums[a] += mesh.normals[b] + mesh.normals[c]; counts[a] += 2
            sums[b] += mesh.normals[a] + mesh.normals[c]; counts[b] += 2
            sums[c] += mesh.normals[a] + mesh.normals[b]; counts[c] += 2
        }
        for i in 0..<vCount {
            let avgN = counts[i] > 0 ? simd_normalize(sums[i] / Float(counts[i])) : mesh.normals[i]
            let crease = max(0, simd_dot(mesh.normals[i], avgN))
            let shade = 0.64 + 0.24 * crease + 0.08 * max(0, mesh.normals[i].y)
            mesh.colors[i] = SIMD3<Float>(shade * 0.98, shade * 0.97, shade * 0.94)
        }
    }

    private static func bilinearSampleRGB(bytes: [UInt8], width: Int, height: Int, u: Float, v: Float) -> SIMD3<Float> {
        let x0 = min(width - 2, max(0, Int(floor(u))))
        let y0 = min(height - 2, max(0, Int(floor(v))))
        let fx = simd_clamp(u - Float(x0), 0, 1)
        let fy = simd_clamp(v - Float(y0), 0, 1)

        @inline(__always)
        func px(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let o = (y * width + x) * 4
            return SIMD3<Float>(Float(bytes[o]), Float(bytes[o + 1]), Float(bytes[o + 2])) / 255.0
        }

        let top = simd_mix(px(x0, y0), px(x0 + 1, y0), SIMD3<Float>(repeating: fx))
        let bot = simd_mix(px(x0, y0 + 1), px(x0 + 1, y0 + 1), SIMD3<Float>(repeating: fx))
        return simd_mix(top, bot, SIMD3<Float>(repeating: fy))
    }

    private static func dilateAtlasGutters(_ atlas: inout [UInt8], size: Int, radius: Int) {
        for _ in 0..<radius {
            let src = atlas
            for y in 1..<(size - 1) {
                for x in 1..<(size - 1) {
                    let idx = (y * size + x) * 4
                    if src[idx + 3] == 255 { continue }
                    var sumR = 0, sumG = 0, sumB = 0, hits = 0
                    for dy in -1...1 {
                        for dx in -1...1 {
                            if dx == 0 && dy == 0 { continue }
                            let nIdx = ((y + dy) * size + (x + dx)) * 4
                            if src[nIdx + 3] == 255 {
                                sumR += Int(src[nIdx])
                                sumG += Int(src[nIdx + 1])
                                sumB += Int(src[nIdx + 2])
                                hits += 1
                            }
                        }
                    }
                    if hits > 0 {
                        atlas[idx] = UInt8(sumR / hits)
                        atlas[idx + 1] = UInt8(sumG / hits)
                        atlas[idx + 2] = UInt8(sumB / hits)
                        atlas[idx + 3] = 255
                    }
                }
            }
        }
        // Set any remaining empty background texels to neutral warm gray & opaque alpha
        for p in stride(from: 0, to: atlas.count, by: 4) {
            if atlas[p + 3] == 0 {
                atlas[p] = 180; atlas[p + 1] = 182; atlas[p + 2] = 186; atlas[p + 3] = 255
            }
        }
    }

    private static func extractRGBABytes(from cgImage: CGImage, maxDimension: Int) -> (bytes: [UInt8], width: Int, height: Int)? {
        let origW = cgImage.width
        let origH = cgImage.height
        let maxDim = max(origW, origH)
        let scale = maxDim > maxDimension ? (Float(maxDimension) / Float(maxDim)) : 1.0
        let width = max(1, Int(Float(origW) * scale))
        let height = max(1, Int(Float(origH) * scale))

        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let ctx = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (bytes, width, height)
    }

    private static func encodeAtlasJPEG(rgba: inout [UInt8], size: Int) -> Data? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &rgba,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ), let cg = ctx.makeImage() else {
            return nil
        }
        return UIImage(cgImage: cg).jpegData(compressionQuality: 0.90)
    }
}
