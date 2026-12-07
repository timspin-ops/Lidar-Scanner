import Foundation
import Metal
import SceneKit
import simd
import UIKit

struct ImportedUSDZData {
    let mesh: ScanMesh
    let thumbnailData: Data?
    let diffuseTextureData: Data?
}

enum USDZMeshImporter {
    static func importUSDZ(from url: URL) -> ImportedUSDZData {
        guard let scene = try? SCNScene(url: url, options: nil) else {
            return ImportedUSDZData(mesh: ScanMesh(), thumbnailData: nil, diffuseTextureData: nil)
        }

        var allVertices: [SIMD3<Float>] = []
        var allNormals: [SIMD3<Float>] = []
        var allUVs: [SIMD2<Float>] = []
        var allTriangles: [SIMD3<UInt32>] = []
        var hadAnyNormals = true
        var hadAnyUVs = true
        var firstDiffuseJPEG: Data?

        func traverse(_ node: SCNNode) {
            if let geom = node.geometry {
                if firstDiffuseJPEG == nil {
                    firstDiffuseJPEG = extractDiffuseJPEG(from: geom.materials)
                }

                let worldMat = node.simdWorldTransform
                let upper3 = simd_float3x3(
                    SIMD3<Float>(worldMat.columns.0.x, worldMat.columns.0.y, worldMat.columns.0.z),
                    SIMD3<Float>(worldMat.columns.1.x, worldMat.columns.1.y, worldMat.columns.1.z),
                    SIMD3<Float>(worldMat.columns.2.x, worldMat.columns.2.y, worldMat.columns.2.z)
                )
                let normalMat = upper3.inverse.transpose

                if let vSrc = geom.sources(for: .vertex).first {
                    let positions = readFloat3Source(vSrc)
                    if !positions.isEmpty {
                        let baseVertexOffset = UInt32(allVertices.count)
                        for p in positions {
                            let wp4 = worldMat * SIMD4<Float>(p.x, p.y, p.z, 1.0)
                            allVertices.append(SIMD3<Float>(wp4.x, wp4.y, wp4.z))
                        }

                        if let nSrc = geom.sources(for: .normal).first {
                            let norms = readFloat3Source(nSrc)
                            if norms.count == positions.count {
                                for n in norms {
                                    let wn = normalMat * n
                                    let len = simd_length(wn)
                                    allNormals.append(len > 1e-6 ? (wn / len) : SIMD3<Float>(0, 1, 0))
                                }
                            } else {
                                hadAnyNormals = false
                                allNormals.append(contentsOf: Array(repeating: SIMD3<Float>(0, 1, 0), count: positions.count))
                            }
                        } else {
                            hadAnyNormals = false
                            allNormals.append(contentsOf: Array(repeating: SIMD3<Float>(0, 1, 0), count: positions.count))
                        }

                        if let uvSrc = geom.sources(for: .texcoord).first {
                            let uvs = readFloat2Source(uvSrc)
                            if uvs.count == positions.count {
                                allUVs.append(contentsOf: uvs)
                            } else {
                                hadAnyUVs = false
                                allUVs.append(contentsOf: Array(repeating: .zero, count: positions.count))
                            }
                        } else {
                            hadAnyUVs = false
                            allUVs.append(contentsOf: Array(repeating: .zero, count: positions.count))
                        }

                        let localCount = UInt32(positions.count)
                        for elem in geom.elements {
                            let parsed = readTriangles(from: elem, maxLocalIndex: localCount)
                            for tri in parsed {
                                allTriangles.append(SIMD3<UInt32>(
                                    baseVertexOffset + tri.x,
                                    baseVertexOffset + tri.y,
                                    baseVertexOffset + tri.z
                                ))
                            }
                        }
                    }
                }
            }

            for child in node.childNodes {
                traverse(child)
            }
        }

        traverse(scene.rootNode)

        var mesh = ScanMesh(
            vertices: allVertices,
            normals: hadAnyNormals ? allNormals : [],
            colors: Array(repeating: SIMD3<Float>(0.80, 0.81, 0.84), count: allVertices.count),
            uvs: hadAnyUVs ? allUVs : [],
            triangles: allTriangles,
            faceClassifications: Array(repeating: MeshSemanticClass.none.rawValue, count: allTriangles.count),
            vertexConfidences: Array(repeating: 0.92, count: allVertices.count),
            vertexIsHealed: Array(repeating: false, count: allVertices.count)
        )
        mesh.ensureConsistentAttributes()
        if !hadAnyNormals && !mesh.isEmpty {
            mesh.recomputeVertexNormals()
        }

        let thumbData = renderSceneThumbnail(scene: scene, fallbackMesh: mesh)
        return ImportedUSDZData(mesh: mesh, thumbnailData: thumbData, diffuseTextureData: firstDiffuseJPEG)
    }

    // MARK: - SceneKit Offscreen Thumbnail

    private static func renderSceneThumbnail(
        scene: SCNScene,
        fallbackMesh: ScanMesh,
        size: CGSize = CGSize(width: 600, height: 750)
    ) -> Data? {
        let renderScene = SCNScene()
        renderScene.background.contents = UIColor(red: 0.07, green: 0.07, blue: 0.08, alpha: 1.0)

        let holder = SCNNode()
        for child in scene.rootNode.childNodes {
            holder.addChildNode(child.clone())
        }

        let (minV, maxV) = holder.boundingBox
        let minF = SIMD3<Float>(minV.x, minV.y, minV.z)
        let maxF = SIMD3<Float>(maxV.x, maxV.y, maxV.z)
        let span = maxF - minF
        let extent = simd_length(span)
        guard extent.isFinite, extent > 1e-4 else {
            if fallbackMesh.isEmpty { return nil }
            let fbNode = MeshTexturer.makeSceneKitNode(mesh: fallbackMesh, renderMode: .clay, textureImage: nil)
            let c = fallbackMesh.centroid()
            fbNode.position = SCNVector3(-c.x, -c.y, -c.z)
            renderScene.rootNode.addChildNode(fbNode)
            let fbBounds = fallbackMesh.boundingBox()
            return snapshotScene(renderScene, extent: simd_length(fbBounds.max - fbBounds.min), size: size)
        }

        let mid = (minF + maxF) * 0.5
        holder.position = SCNVector3(-mid.x, -mid.y, -mid.z)
        renderScene.rootNode.addChildNode(holder)
        return snapshotScene(renderScene, extent: extent, size: size)
    }

    private static func snapshotScene(_ renderScene: SCNScene, extent: Float, size: CGSize) -> Data? {
        let camDist = max(0.35, extent * 1.38)
        let camNode = SCNNode()
        camNode.camera = SCNCamera()
        camNode.camera?.zNear = 0.01
        camNode.camera?.zFar = 60
        camNode.camera?.fieldOfView = 50
        camNode.position = SCNVector3(camDist * 0.52, camDist * 0.38, camDist * 0.80)
        camNode.look(at: SCNVector3Zero)
        renderScene.rootNode.addChildNode(camNode)

        let keyLight = SCNNode()
        keyLight.light = SCNLight()
        keyLight.light?.type = .directional
        keyLight.light?.intensity = 1050
        keyLight.eulerAngles = SCNVector3(-Float.pi / 3, Float.pi / 4, 0)
        renderScene.rootNode.addChildNode(keyLight)

        let rimLight = SCNNode()
        rimLight.light = SCNLight()
        rimLight.light?.type = .directional
        rimLight.light?.intensity = 550
        rimLight.eulerAngles = SCNVector3(Float.pi / 5, -Float.pi * 0.75, 0)
        renderScene.rootNode.addChildNode(rimLight)

        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 650
        renderScene.rootNode.addChildNode(ambient)

        let device = MTLCreateSystemDefaultDevice()
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = renderScene
        renderer.pointOfView = camNode
        let image = renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
        return image.jpegData(compressionQuality: 0.88)
    }

    // MARK: - Geometry Source & Index Parsing

    private static func extractDiffuseJPEG(from materials: [SCNMaterial]) -> Data? {
        for mat in materials {
            if let img = mat.diffuse.contents as? UIImage {
                return img.jpegData(compressionQuality: 0.90)
            }
            if let url = mat.diffuse.contents as? URL,
               let data = try? Data(contentsOf: url),
               let img = UIImage(data: data) {
                return img.jpegData(compressionQuality: 0.90)
            }
        }
        return nil
    }

    private static func readFloat3Source(_ source: SCNGeometrySource) -> [SIMD3<Float>] {
        guard source.usesFloatComponents,
              source.componentsPerVector >= 3,
              source.bytesPerComponent == 4 else {
            return []
        }
        let count = source.vectorCount
        guard count > 0 else { return [] }
        let data = source.data
        let strideBytes = source.dataStride
        let offset = source.dataOffset

        var out: [SIMD3<Float>] = []
        out.reserveCapacity(count)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0..<count {
                let ptr = offset + i * strideBytes
                guard ptr + 12 <= raw.count else { break }
                var x: Float = 0; var y: Float = 0; var z: Float = 0
                memcpy(&x, base.advanced(by: ptr), 4)
                memcpy(&y, base.advanced(by: ptr + 4), 4)
                memcpy(&z, base.advanced(by: ptr + 8), 4)
                out.append(SIMD3<Float>(x, y, z))
            }
        }
        return out
    }

    private static func readFloat2Source(_ source: SCNGeometrySource) -> [SIMD2<Float>] {
        guard source.usesFloatComponents,
              source.componentsPerVector >= 2,
              source.bytesPerComponent == 4 else {
            return []
        }
        let count = source.vectorCount
        guard count > 0 else { return [] }
        let data = source.data
        let strideBytes = source.dataStride
        let offset = source.dataOffset

        var out: [SIMD2<Float>] = []
        out.reserveCapacity(count)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0..<count {
                let ptr = offset + i * strideBytes
                guard ptr + 8 <= raw.count else { break }
                var u: Float = 0; var v: Float = 0
                memcpy(&u, base.advanced(by: ptr), 4)
                memcpy(&v, base.advanced(by: ptr + 4), 4)
                out.append(SIMD2<Float>(u, v))
            }
        }
        return out
    }

    private static func readTriangles(from element: SCNGeometryElement, maxLocalIndex: UInt32) -> [SIMD3<UInt32>] {
        let bpi = element.bytesPerIndex
        guard bpi == 2 || bpi == 4 else { return [] }
        let data = element.data
        let totalInts = data.count / bpi
        guard totalInts >= 3 else { return [] }

        var indices = [UInt32](repeating: 0, count: totalInts)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            if bpi == 2 {
                for i in 0..<totalInts {
                    var u16: UInt16 = 0
                    memcpy(&u16, base.advanced(by: i * 2), 2)
                    indices[i] = UInt32(u16)
                }
            } else {
                for i in 0..<totalInts {
                    var u32: UInt32 = 0
                    memcpy(&u32, base.advanced(by: i * 4), 4)
                    indices[i] = u32
                }
            }
        }

        var tris: [SIMD3<UInt32>] = []
        switch element.primitiveType {
        case .triangles:
            let triCount = min(element.primitiveCount, indices.count / 3)
            tris.reserveCapacity(triCount)
            for t in 0..<triCount {
                let a = indices[t * 3]
                let b = indices[t * 3 + 1]
                let c = indices[t * 3 + 2]
                if a < maxLocalIndex && b < maxLocalIndex && c < maxLocalIndex && a != b && b != c && a != c {
                    tris.append(SIMD3<UInt32>(a, b, c))
                }
            }
        case .triangleStrip:
            let count = min(element.primitiveCount, max(0, indices.count - 2))
            tris.reserveCapacity(count)
            for t in 0..<count {
                let a = indices[t]
                let b = (t % 2 == 0) ? indices[t + 1] : indices[t + 2]
                let c = (t % 2 == 0) ? indices[t + 2] : indices[t + 1]
                if a < maxLocalIndex && b < maxLocalIndex && c < maxLocalIndex && a != b && b != c && a != c {
                    tris.append(SIMD3<UInt32>(a, b, c))
                }
            }
        case .polygon:
            let polyCount = element.primitiveCount
            guard polyCount > 0, indices.count > polyCount else { return [] }
            var cursor = polyCount
            for p in 0..<polyCount {
                let nVerts = Int(indices[p])
                guard nVerts >= 3, cursor + nVerts <= indices.count else {
                    cursor += max(0, nVerts)
                    continue
                }
                let v0 = indices[cursor]
                for k in 1..<(nVerts - 1) {
                    let v1 = indices[cursor + k]
                    let v2 = indices[cursor + k + 1]
                    if v0 < maxLocalIndex && v1 < maxLocalIndex && v2 < maxLocalIndex && v0 != v1 && v1 != v2 && v0 != v2 {
                        tris.append(SIMD3<UInt32>(v0, v1, v2))
                    }
                }
                cursor += nVerts
            }
        default:
            break
        }
        return tris
    }
}
