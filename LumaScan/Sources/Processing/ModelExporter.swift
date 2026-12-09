import Foundation
import Metal
import SceneKit
import simd
import UIKit

enum ModelExporter {
    enum ExportError: Error {
        case emptyGeometry
        case failedToWriteUSDZ
    }

    static func export(
        format: ExportFormat,
        mesh: ScanMesh,
        pointCloud: PointCloudData,
        textureImage: UIImage? = nil,
        scanName: String,
        directory: URL
    ) throws -> URL {
        let safeName = sanitizeFilename(scanName)
        let outURL = directory.appendingPathComponent("\(safeName).\(format.fileExtension)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        switch format {
        case .usdz:
            try exportUSDZ(mesh: mesh, textureImage: textureImage, to: outURL)
        case .obj:
            try exportOBJ(mesh: mesh, textureImage: textureImage, to: outURL)
        case .stl:
            try exportBinarySTL(mesh: mesh, to: outURL)
        case .ply:
            if !pointCloud.isEmpty {
                try exportPLY(pointCloud: pointCloud, to: outURL)
            } else {
                try exportMeshPLY(mesh: mesh, to: outURL)
            }
        }
        return outURL
    }

    static func exportUSDZ(mesh: ScanMesh, textureImage: UIImage? = nil, to url: URL) throws {
        guard !mesh.isEmpty else { throw ExportError.emptyGeometry }

        // Normalize model so X/Z center is at origin and bottom rests at y = 0 for AR Quick Look placement
        var arMesh = mesh
        let bounds = arMesh.boundingBox()
        let centerXZ = SIMD3<Float>(
            (bounds.min.x + bounds.max.x) * 0.5,
            bounds.min.y,
            (bounds.min.z + bounds.max.z) * 0.5
        )
        for i in 0..<arMesh.vertices.count {
            arMesh.vertices[i] -= centerXZ
        }

        let scene = SCNScene()
        var tempTextureURL: URL? = nil
        if arMesh.hasUVs, let texData = textureImage?.jpegData(compressionQuality: 0.90) {
            let tURL = url.deletingLastPathComponent().appendingPathComponent("ar_tex_\(UUID().uuidString).jpg")
            try? texData.write(to: tURL, options: .atomic)
            tempTextureURL = tURL
        }

        let node = MeshTexturer.makeSceneKitNode(mesh: arMesh, renderMode: .textured, textureImage: textureImage)
        if let tempTextureURL, let mat = node.geometry?.firstMaterial {
            mat.lightingModel = .physicallyBased
            mat.diffuse.contents = tempTextureURL
            mat.roughness.contents = 0.88
            mat.metalness.contents = 0.0
        }
        scene.rootNode.addChildNode(node)

        // Force SceneKit to prepare the geometry/material graph before archiving to USDZ
        if let dev = MTLCreateSystemDefaultDevice() {
            let offscreen = SCNRenderer(device: dev, options: nil)
            offscreen.scene = scene
            _ = offscreen.prepare(node, shouldAbortBlock: nil)
        }

        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        let ok = scene.write(to: url, options: nil, delegate: nil, progressHandler: nil)
        if let tempTextureURL {
            try? FileManager.default.removeItem(at: tempTextureURL)
        }
        guard ok else { throw ExportError.failedToWriteUSDZ }
    }

    static func exportOBJ(mesh: ScanMesh, textureImage: UIImage? = nil, to url: URL) throws {
        var m = mesh
        m.ensureConsistentAttributes()
        guard !m.isEmpty else { throw ExportError.emptyGeometry }

        let hasAtlas = m.hasUVs && textureImage != nil
        var lines: [String] = ["# Wallwright OBJ Export", "# Vertices: \(m.vertices.count), Faces: \(m.triangles.count)"]
        lines.reserveCapacity(m.vertices.count * 3 + m.triangles.count + 6)

        if hasAtlas, let texData = textureImage?.jpegData(compressionQuality: 0.90) {
            let baseName = url.deletingPathExtension().lastPathComponent
            let mtlName = "\(baseName).mtl"
            let texName = "\(baseName)_texture.jpg"
            let dir = url.deletingLastPathComponent()

            try texData.write(to: dir.appendingPathComponent(texName), options: .atomic)
            let mtlText = """
            # Wallwright Material
            newmtl luma_mat
            Ka 0.15 0.15 0.15
            Kd 1.00 1.00 1.00
            Ks 0.08 0.08 0.08
            Ns 18.0
            illum 2
            map_Kd \(texName)
            """
            try mtlText.write(to: dir.appendingPathComponent(mtlName), atomically: true, encoding: .utf8)
            lines.append("mtllib \(mtlName)")
            lines.append("usemtl luma_mat")
        }

        for i in 0..<m.vertices.count {
            let v = m.vertices[i]
            let c = m.colors[i]
            lines.append(String(format: "v %.6f %.6f %.6f %.4f %.4f %.4f", v.x, v.y, v.z, c.x, c.y, c.z))
        }
        if m.hasUVs {
            for uv in m.uvs {
                // OBJ UV origin is bottom-left (v = 1 - imageV)
                lines.append(String(format: "vt %.6f %.6f", uv.x, 1.0 - uv.y))
            }
        }
        for n in m.normals {
            lines.append(String(format: "vn %.5f %.5f %.5f", n.x, n.y, n.z))
        }
        for tri in m.triangles {
            let a = tri.x + 1
            let b = tri.y + 1
            let c = tri.z + 1
            if m.hasUVs {
                lines.append("f \(a)/\(a)/\(a) \(b)/\(b)/\(b) \(c)/\(c)/\(c)")
            } else {
                lines.append("f \(a)//\(a) \(b)//\(b) \(c)//\(c)")
            }
        }

        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    static func exportBinarySTL(mesh: ScanMesh, to url: URL) throws {
        guard !mesh.isEmpty else { throw ExportError.emptyGeometry }
        var data = Data()
        data.reserveCapacity(84 + mesh.triangles.count * 50)

        let headerText = "Wallwright Watertight STL".utf8
        var header = [UInt8](repeating: 0, count: 80)
        for (i, b) in headerText.prefix(80).enumerated() {
            header[i] = b
        }
        data.append(contentsOf: header)

        var triCount = UInt32(mesh.triangles.count).littleEndian
        withUnsafeBytes(of: &triCount) { data.append(contentsOf: $0) }

        let scale: Float = 1000.0
        for tri in mesh.triangles {
            let v0 = mesh.vertices[Int(tri.x)] * scale
            let v1 = mesh.vertices[Int(tri.y)] * scale
            let v2 = mesh.vertices[Int(tri.z)] * scale
            let n = simd_normalize(simd_cross(v1 - v0, v2 - v0))
            let safeN = n.x.isFinite && n.y.isFinite && n.z.isFinite ? n : SIMD3<Float>(0, 1, 0)

            for vec in [safeN, v0, v1, v2] {
                for comp in [vec.x, vec.y, vec.z] {
                    var bits = comp.bitPattern.littleEndian
                    withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
                }
            }
            var attr: UInt16 = 0
            withUnsafeBytes(of: &attr) { data.append(contentsOf: $0) }
        }

        try data.write(to: url, options: .atomic)
    }

    static func exportPLY(pointCloud: PointCloudData, to url: URL) throws {
        guard !pointCloud.isEmpty else { throw ExportError.emptyGeometry }
        var lines: [String] = [
            "ply",
            "format ascii 1.0",
            "comment Generated by Wallwright",
            "element vertex \(pointCloud.points.count)",
            "property float x",
            "property float y",
            "property float z",
            "property uchar red",
            "property uchar green",
            "property uchar blue",
            "end_header"
        ]
        lines.reserveCapacity(pointCloud.points.count + 12)

        for pt in pointCloud.points {
            let r = Int(min(255, max(0, (pt.color.x * 255.0).rounded())))
            let g = Int(min(255, max(0, (pt.color.y * 255.0).rounded())))
            let b = Int(min(255, max(0, (pt.color.z * 255.0).rounded())))
            lines.append(String(format: "%.5f %.5f %.5f %d %d %d", pt.position.x, pt.position.y, pt.position.z, r, g, b))
        }

        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    static func exportMeshPLY(mesh: ScanMesh, to url: URL) throws {
        var m = mesh
        m.ensureConsistentAttributes()
        guard !m.isEmpty else { throw ExportError.emptyGeometry }

        var lines: [String] = [
            "ply",
            "format ascii 1.0",
            "comment Generated by Wallwright",
            "element vertex \(m.vertices.count)",
            "property float x",
            "property float y",
            "property float z",
            "property uchar red",
            "property uchar green",
            "property uchar blue",
            "element face \(m.triangles.count)",
            "property list uchar int vertex_indices",
            "end_header"
        ]
        lines.reserveCapacity(m.vertices.count + m.triangles.count + 14)

        for i in 0..<m.vertices.count {
            let v = m.vertices[i]
            let c = m.colors[i]
            let r = Int(min(255, max(0, (c.x * 255.0).rounded())))
            let g = Int(min(255, max(0, (c.y * 255.0).rounded())))
            let b = Int(min(255, max(0, (c.z * 255.0).rounded())))
            lines.append(String(format: "%.5f %.5f %.5f %d %d %d", v.x, v.y, v.z, r, g, b))
        }
        for tri in m.triangles {
            lines.append("3 \(tri.x) \(tri.y) \(tri.z)")
        }

        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private static func sanitizeFilename(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ "))
        let filtered = name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let collapsed = String(filtered).trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.isEmpty ? "Wallwright_Export" : collapsed.replacingOccurrences(of: " ", with: "_")
    }
}
