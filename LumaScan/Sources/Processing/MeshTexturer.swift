import CoreGraphics
import Foundation
import SceneKit
import simd
import UIKit

enum MeshTexturer {
    struct LoadedKeyframe {
        let record: KeyframeRecord
        let viewMatrix: simd_float4x4
        let intrinsics: simd_float3x3
        let cameraPos: SIMD3<Float>
        let cameraForward: SIMD3<Float>
        let rgbaBytes: [UInt8]
        let width: Int
        let height: Int
        let depthMap: KeyframeDepthMap?
    }

    /// Projects mesh vertices into sharp RGB keyframes using occlusion + normal-angle + sharpness weighting,
    /// falling back to the nearest voxel point cloud / TSDF color when occluded or unframed.
    static func colorizeMesh(
        _ mesh: inout ScanMesh,
        keyframes: [KeyframeRecord],
        imagesByID: [UUID: CGImage],
        depthMapsByID: [UUID: KeyframeDepthMap] = [:],
        fallbackCloud: PointCloudData,
        onlyInsideRegion: HealRegion? = nil
    ) {
        mesh.ensureConsistentAttributes()
        guard !mesh.vertices.isEmpty else { return }

        let loadedFrames: [LoadedKeyframe] = keyframes.compactMap { kf in
            guard let cg = imagesByID[kf.id],
                  let rgba = extractRGBABytes(from: cg) else {
                return nil
            }
            let camToWorld = kf.simdTransform
            let worldToCam = camToWorld.inverse
            let camPos = SIMD3<Float>(camToWorld.columns.3.x, camToWorld.columns.3.y, camToWorld.columns.3.z)
            let camFwd = -SIMD3<Float>(camToWorld.columns.2.x, camToWorld.columns.2.y, camToWorld.columns.2.z)
            return LoadedKeyframe(
                record: kf,
                viewMatrix: worldToCam,
                intrinsics: kf.simdIntrinsics,
                cameraPos: camPos,
                cameraForward: simd_normalize(camFwd),
                rgbaBytes: rgba.bytes,
                width: rgba.width,
                height: rgba.height,
                depthMap: depthMapsByID[kf.id]
            )
        }

        let bucketSize: Float = 0.025
        var cloudBuckets: [SIMD3<Int32>: ColoredPoint] = [:]
        cloudBuckets.reserveCapacity(fallbackCloud.points.count / 2)
        for pt in fallbackCloud.points {
            let bk = SIMD3<Int32>(
                Int32(floor(pt.position.x / bucketSize)),
                Int32(floor(pt.position.y / bucketSize)),
                Int32(floor(pt.position.z / bucketSize))
            )
            if cloudBuckets[bk] == nil {
                cloudBuckets[bk] = pt
            }
        }

        let regionRadiusSq = onlyInsideRegion.map { $0.radius * $0.radius }
        var hasValidColor = Array(repeating: false, count: mesh.vertices.count)

        for vIdx in 0..<mesh.vertices.count {
            let pos = mesh.vertices[vIdx]
            if let region = onlyInsideRegion, let rSq = regionRadiusSq {
                if simd_length_squared(pos - region.center) > rSq {
                    hasValidColor[vIdx] = true
                    continue
                }
            }
            let normal = vIdx < mesh.normals.count ? mesh.normals[vIdx] : SIMD3<Float>(0, 1, 0)

            var weightedColor = SIMD3<Float>.zero
            var totalWeight: Float = 0

            for kf in loadedFrames {
                let toCam = kf.cameraPos - pos
                let dist = simd_length(toCam)
                guard dist > 0.12, dist < 5.0 else { continue }
                let viewDir = toCam / dist

                let facing = simd_dot(normal, viewDir)
                guard facing > 0.12 else { continue }

                let camSpace4 = kf.viewMatrix * SIMD4<Float>(pos.x, pos.y, pos.z, 1.0)
                let depth = -camSpace4.z
                guard depth > 0.12 else { continue }

                let fx = kf.intrinsics.columns.0.x
                let fy = kf.intrinsics.columns.1.y
                let cx = kf.intrinsics.columns.2.x
                let cy = kf.intrinsics.columns.2.y

                let scaleX = Float(kf.width) / Float(max(1, kf.record.imageWidth))
                let scaleY = Float(kf.height) / Float(max(1, kf.record.imageHeight))

                let u = (camSpace4.x / depth) * fx * scaleX + cx * scaleX
                let v = (-camSpace4.y / depth) * fy * scaleY + cy * scaleY

                let ix = Int(u.rounded())
                let iy = Int(v.rounded())
                guard ix >= 2, ix < kf.width - 2, iy >= 2, iy < kf.height - 2 else { continue }

                if let dMap = kf.depthMap,
                   let measured = dMap.sampleBilinear(u: u / Float(kf.width), v: v / Float(kf.height)) {
                    if depth > measured + 0.065 {
                        continue
                    }
                }

                let nx = (u / Float(kf.width)) - 0.5
                let ny = (v / Float(kf.height)) - 0.5
                let centerWeight = max(0.15, 1.0 - 1.4 * sqrt(nx * nx + ny * ny))
                let sharpnessWeight = min(2.0, max(0.4, kf.record.sharpnessScore / 24.0))
                let weight = (facing * facing) * centerWeight * sharpnessWeight / (0.28 + dist)

                let offset = (iy * kf.width + ix) * 4
                let r = Float(kf.rgbaBytes[offset]) / 255.0
                let g = Float(kf.rgbaBytes[offset + 1]) / 255.0
                let b = Float(kf.rgbaBytes[offset + 2]) / 255.0

                weightedColor += SIMD3<Float>(r, g, b) * weight
                totalWeight += weight
            }

            if totalWeight > 0.001 {
                mesh.colors[vIdx] = simd_clamp(weightedColor / totalWeight, .zero, SIMD3<Float>(repeating: 1))
                mesh.vertexConfidences[vIdx] = min(1.0, max(mesh.vertexConfidences[vIdx], 0.85))
                hasValidColor[vIdx] = true
            } else {
                let bx = Int32(floor(pos.x / bucketSize))
                let by = Int32(floor(pos.y / bucketSize))
                let bz = Int32(floor(pos.z / bucketSize))
                var accumCol = SIMD3<Float>.zero
                var hits = 0
                for dz in Int32(-1)...Int32(1) {
                    for dy in Int32(-1)...Int32(1) {
                        for dx in Int32(-1)...Int32(1) {
                            if let pt = cloudBuckets[SIMD3<Int32>(bx + dx, by + dy, bz + dz)] {
                                accumCol += pt.color
                                hits += 1
                            }
                        }
                    }
                }
                if hits > 0 {
                    mesh.colors[vIdx] = accumCol / Float(hits)
                    hasValidColor[vIdx] = true
                }
            }
        }

        // Propagate real photo/cloud colors across adjacent mesh vertices so unprojected vertices aren't bright gray specks
        if !mesh.triangles.isEmpty {
            var adj = [[Int]](repeating: [], count: mesh.vertices.count)
            for tri in mesh.triangles {
                let a = Int(tri.x), b = Int(tri.y), c = Int(tri.z)
                adj[a].append(b); adj[a].append(c)
                adj[b].append(a); adj[b].append(c)
                adj[c].append(a); adj[c].append(b)
            }
            for _ in 0..<4 {
                var nextCols = mesh.colors
                var nextValid = hasValidColor
                for vi in 0..<mesh.vertices.count where !hasValidColor[vi] {
                    var sum = SIMD3<Float>.zero
                    var count = 0
                    for nb in adj[vi] where hasValidColor[nb] {
                        sum += mesh.colors[nb]
                        count += 1
                    }
                    if count > 0 {
                        nextCols[vi] = sum / Float(count)
                        nextValid[vi] = true
                    }
                }
                mesh.colors = nextCols
                hasValidColor = nextValid
            }
        }
    }

    /// Builds a SceneKit geometry node for interactive inspection & USDZ export.
    static func makeSceneKitNode(
        mesh: ScanMesh,
        renderMode: ScanViewRenderMode,
        textureImage: UIImage? = nil
    ) -> SCNNode {
        var m = mesh
        m.ensureConsistentAttributes()
        guard !m.vertices.isEmpty, !m.triangles.isEmpty else { return SCNNode() }

        let vData = Data(bytes: m.vertices, count: m.vertices.count * MemoryLayout<SIMD3<Float>>.stride)
        let vertexSource = SCNGeometrySource(
            data: vData,
            semantic: .vertex,
            vectorCount: m.vertices.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<SIMD3<Float>>.stride
        )

        let nData = Data(bytes: m.normals, count: m.normals.count * MemoryLayout<SIMD3<Float>>.stride)
        let normalSource = SCNGeometrySource(
            data: nData,
            semantic: .normal,
            vectorCount: m.normals.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<SIMD3<Float>>.stride
        )

        let useUVTexture = (renderMode == .textured && m.hasUVs && textureImage != nil)

        var sources: [SCNGeometrySource] = [vertexSource, normalSource]
        if useUVTexture {
            let uvData = Data(bytes: m.uvs, count: m.uvs.count * MemoryLayout<SIMD2<Float>>.stride)
            let uvSource = SCNGeometrySource(
                data: uvData,
                semantic: .texcoord,
                vectorCount: m.uvs.count,
                usesFloatComponents: true,
                componentsPerVector: 2,
                bytesPerComponent: MemoryLayout<Float>.size,
                dataOffset: 0,
                dataStride: MemoryLayout<SIMD2<Float>>.stride
            )
            sources.append(uvSource)
        } else {
            let displayColors: [SIMD3<Float>] = {
                switch renderMode {
                case .textured, .pointCloud:
                    return m.colors
                case .clay:
                    return Array(repeating: SIMD3<Float>(0.84, 0.83, 0.80), count: m.vertices.count)
                case .wireframe:
                    return Array(repeating: SIMD3<Float>(0.88, 0.91, 0.96), count: m.vertices.count)
                case .qualityHeatmap:
                    return (0..<m.vertices.count).map { idx in
                        if m.vertexIsHealed[idx] {
                            return SIMD3<Float>(0.68, 0.42, 0.98)
                        }
                        let c = simd_clamp(m.vertexConfidences[idx], 0, 1)
                        if c < 0.5 {
                            return simd_mix(SIMD3<Float>(0.96, 0.28, 0.24), SIMD3<Float>(0.98, 0.72, 0.20), SIMD3<Float>(repeating: c * 2.0))
                        } else {
                            return simd_mix(SIMD3<Float>(0.98, 0.72, 0.20), SIMD3<Float>(0.18, 0.84, 0.56), SIMD3<Float>(repeating: (c - 0.5) * 2.0))
                        }
                    }
                }
            }()

            let cData = Data(bytes: displayColors, count: displayColors.count * MemoryLayout<SIMD3<Float>>.stride)
            let colorSource = SCNGeometrySource(
                data: cData,
                semantic: .color,
                vectorCount: displayColors.count,
                usesFloatComponents: true,
                componentsPerVector: 3,
                bytesPerComponent: MemoryLayout<Float>.size,
                dataOffset: 0,
                dataStride: MemoryLayout<SIMD3<Float>>.stride
            )
            sources.append(colorSource)
        }

        var flatIndices: [UInt32] = []
        flatIndices.reserveCapacity(m.triangles.count * 3)
        for t in m.triangles {
            flatIndices.append(t.x)
            flatIndices.append(t.y)
            flatIndices.append(t.z)
        }
        let idxData = Data(bytes: flatIndices, count: flatIndices.count * MemoryLayout<UInt32>.size)
        let element = SCNGeometryElement(
            data: idxData,
            primitiveType: .triangles,
            primitiveCount: m.triangles.count,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )

        let geometry = SCNGeometry(sources: sources, elements: [element])
        let material = SCNMaterial()
        material.isDoubleSided = true

        switch renderMode {
        case .wireframe:
            material.lightingModel = .constant
            material.diffuse.contents = UIColor.white
            material.fillMode = .lines
        case .qualityHeatmap:
            material.lightingModel = .lambert
            material.diffuse.contents = UIColor.white
            material.fillMode = .fill
        case .clay:
            material.lightingModel = .physicallyBased
            material.diffuse.contents = UIColor(white: 0.86, alpha: 1.0)
            material.roughness.contents = 0.78
            material.metalness.contents = 0.02
            material.fillMode = .fill
        case .textured, .pointCloud:
            material.lightingModel = .physicallyBased
            material.diffuse.contents = useUVTexture ? textureImage : UIColor.white
            if useUVTexture {
                material.diffuse.minificationFilter = .linear
                material.diffuse.magnificationFilter = .linear
                material.diffuse.mipFilter = .linear
                material.diffuse.wrapS = .clamp
                material.diffuse.wrapT = .clamp
            }
            material.roughness.contents = 0.90
            material.metalness.contents = 0.0
            material.fillMode = .fill
        }
        geometry.materials = [material]

        let node = SCNNode(geometry: geometry)
        node.name = "scanMeshNode"
        return node
    }

    static func makePointCloudNode(cloud: PointCloudData) -> SCNNode {
        guard !cloud.points.isEmpty else { return SCNNode() }
        let positions = cloud.points.map { $0.position }
        let colors = cloud.points.map { $0.color }

        let pData = Data(bytes: positions, count: positions.count * MemoryLayout<SIMD3<Float>>.stride)
        let cData = Data(bytes: colors, count: colors.count * MemoryLayout<SIMD3<Float>>.stride)

        let vSrc = SCNGeometrySource(
            data: pData,
            semantic: .vertex,
            vectorCount: positions.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<SIMD3<Float>>.stride
        )
        let cSrc = SCNGeometrySource(
            data: cData,
            semantic: .color,
            vectorCount: colors.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: 0,
            dataStride: MemoryLayout<SIMD3<Float>>.stride
        )

        let indices = Array(UInt32(0)..<UInt32(positions.count))
        let iData = Data(bytes: indices, count: indices.count * MemoryLayout<UInt32>.size)
        let elem = SCNGeometryElement(
            data: iData,
            primitiveType: .point,
            primitiveCount: positions.count,
            bytesPerIndex: MemoryLayout<UInt32>.size
        )
        elem.pointSize = 4.0
        elem.minimumPointScreenSpaceRadius = 2.0
        elem.maximumPointScreenSpaceRadius = 6.5

        let geometry = SCNGeometry(sources: [vSrc, cSrc], elements: [elem])
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = UIColor.white
        geometry.materials = [mat]
        return SCNNode(geometry: geometry)
    }

    /// Renders a clean studio-lit thumbnail JPEG offscreen using SceneKit when saving or updating a scan.
    @MainActor
    static func renderThumbnail(
        mesh: ScanMesh,
        textureImage: UIImage? = nil,
        size: CGSize = CGSize(width: 600, height: 750)
    ) -> Data? {
        guard !mesh.isEmpty else { return nil }
        let scene = SCNScene()
        scene.background.contents = UIColor(red: 0.07, green: 0.07, blue: 0.08, alpha: 1.0)

        let modelNode = makeSceneKitNode(mesh: mesh, renderMode: .textured, textureImage: textureImage)
        let center = mesh.centroid()
        modelNode.position = SCNVector3(-center.x, -center.y, -center.z)
        scene.rootNode.addChildNode(modelNode)

        let bounds = mesh.boundingBox()
        let extent = simd_length(bounds.max - bounds.min)
        let camDist = max(0.55, extent * 1.42)

        let camNode = SCNNode()
        camNode.camera = SCNCamera()
        camNode.camera?.zNear = 0.02
        camNode.camera?.zFar = 60
        camNode.position = SCNVector3(camDist * 0.52, camDist * 0.38, camDist * 0.80)
        camNode.look(at: SCNVector3Zero)
        scene.rootNode.addChildNode(camNode)

        let keyLight = SCNNode()
        keyLight.light = SCNLight()
        keyLight.light?.type = .directional
        keyLight.light?.intensity = 1050
        keyLight.eulerAngles = SCNVector3(-Float.pi / 3, Float.pi / 4, 0)
        scene.rootNode.addChildNode(keyLight)

        let rimLight = SCNNode()
        rimLight.light = SCNLight()
        rimLight.light?.type = .directional
        rimLight.light?.intensity = 550
        rimLight.eulerAngles = SCNVector3(Float.pi / 5, -Float.pi * 0.75, 0)
        scene.rootNode.addChildNode(rimLight)

        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 620
        scene.rootNode.addChildNode(ambient)

        let renderer = SCNRenderer(device: nil, options: nil)
        renderer.scene = scene
        renderer.pointOfView = camNode
        let image = renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
        return image.jpegData(compressionQuality: 0.88)
    }

    // MARK: - CGImage RGBA Extraction

    private static func extractRGBABytes(from cgImage: CGImage) -> (bytes: [UInt8], width: Int, height: Int)? {
        let origW = cgImage.width
        let origH = cgImage.height
        let maxDim = max(origW, origH)
        let scale = maxDim > 1080 ? (1080.0 / Float(maxDim)) : 1.0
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
}
