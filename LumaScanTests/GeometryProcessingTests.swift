import XCTest
import simd
@testable import LumaScan

final class GeometryProcessingTests: XCTestCase {

    func testSpatialVoxelGridDeduplicatesAndFiltersOutliers() {
        let grid = SpatialVoxelGrid(voxelSize: 0.01)

        // Insert a dense 3x3 cluster of observations
        for x in 0..<3 {
            for y in 0..<3 {
                let pos = SIMD3<Float>(Float(x) * 0.008, Float(y) * 0.008, 0)
                grid.insert(position: pos, color: SIMD3<Float>(0.2, 0.8, 0.9), confidence: 0.9)
                grid.insert(position: pos + SIMD3<Float>(0.001, 0, 0), color: SIMD3<Float>(0.2, 0.8, 0.9), confidence: 0.9)
            }
        }
        // Insert an isolated single-observation outlier far away
        for i in 0..<70 {
            let p = SIMD3<Float>(Float(i % 8) * 0.009, Float(i / 8) * 0.009, 0.009)
            grid.insert(position: p, color: SIMD3<Float>(0.2, 0.8, 0.9), confidence: 0.9)
            grid.insert(position: p, color: SIMD3<Float>(0.2, 0.8, 0.9), confidence: 0.9)
        }
        grid.insert(position: SIMD3<Float>(4.0, 4.0, 4.0), color: SIMD3<Float>(1, 0, 0), confidence: 0.4)

        let cloud = grid.extractPointCloud(minObservations: 1, applyOutlierFilter: true)
        XCTAssertFalse(cloud.points.contains(where: { $0.position.x > 3.0 }), "Isolated flying pixel should be filtered out")
        XCTAssertGreaterThan(cloud.count, 10)
    }

    func testMeshBuilderWeldsChunkSeamsAndSerializes() throws {
        let chunkA = RawMeshChunk(
            vertices: [
                SIMD3<Float>(0, 0, 0),
                SIMD3<Float>(1, 0, 0),
                SIMD3<Float>(0, 1, 0)
            ],
            normals: Array(repeating: SIMD3<Float>(0, 0, 1), count: 3),
            triangles: [SIMD3<UInt32>(0, 1, 2)],
            faceClassifications: [0]
        )
        // Chunk B shares edge (1,0,0)-(0,1,0) within weld tolerance
        let chunkB = RawMeshChunk(
            vertices: [
                SIMD3<Float>(1.0004, 0, 0),
                SIMD3<Float>(1, 1, 0),
                SIMD3<Float>(0, 1.0004, 0)
            ],
            normals: Array(repeating: SIMD3<Float>(0, 0, 1), count: 3),
            triangles: [SIMD3<UInt32>(0, 1, 2)],
            faceClassifications: [0]
        )

        let welded = MeshBuilder.buildWeldedMesh(fromChunks: [chunkA, chunkB], weldTolerance: 0.002)
        XCTAssertEqual(welded.vertices.count, 4, "Shared seam vertices should weld to 4 unique vertices")
        XCTAssertEqual(welded.triangles.count, 2)

        let encoded = welded.encodeBinary()
        let decoded = try ScanMesh.decodeBinary(encoded)
        XCTAssertEqual(decoded.vertices.count, welded.vertices.count)
        XCTAssertEqual(decoded.triangles, welded.triangles)
    }

    func testMeshHealerClosesOpenBoxCut() {
        // Build a unit cube missing its bottom face (y = 0) to simulate a floor cut
        let vertices: [SIMD3<Float>] = [
            SIMD3<Float>(0, 0, 0), // 0
            SIMD3<Float>(1, 0, 0), // 1
            SIMD3<Float>(1, 0, 1), // 2
            SIMD3<Float>(0, 0, 1), // 3
            SIMD3<Float>(0, 1, 0), // 4
            SIMD3<Float>(1, 1, 0), // 5
            SIMD3<Float>(1, 1, 1), // 6
            SIMD3<Float>(0, 1, 1)  // 7
        ]
        // 5 faces = 10 triangles (front, right, back, left, top), bottom open (4 boundary edges)
        let tris: [SIMD3<UInt32>] = [
            // Front (z=1)
            SIMD3<UInt32>(3, 2, 6), SIMD3<UInt32>(3, 6, 7),
            // Right (x=1)
            SIMD3<UInt32>(2, 1, 5), SIMD3<UInt32>(2, 5, 6),
            // Back (z=0)
            SIMD3<UInt32>(1, 0, 4), SIMD3<UInt32>(1, 4, 5),
            // Left (x=0)
            SIMD3<UInt32>(0, 3, 7), SIMD3<UInt32>(0, 7, 4),
            // Top (y=1)
            SIMD3<UInt32>(7, 6, 5), SIMD3<UInt32>(7, 5, 4)
        ]

        var mesh = ScanMesh(
            vertices: vertices,
            colors: Array(repeating: SIMD3<Float>(0.2, 0.7, 0.9), count: 8),
            triangles: tris,
            faceClassifications: Array(repeating: 0, count: tris.count)
        )
        mesh.ensureConsistentAttributes()

        XCTAssertEqual(MeshHealer.countBoundaryEdges(triangles: mesh.triangles), 4)
        let (healed, report) = MeshHealer.healCutsAndHoles(mesh: mesh)

        XCTAssertEqual(report.holesFound, 1)
        XCTAssertEqual(report.holesFilled, 1)
        XCTAssertEqual(report.remainingBoundaryEdges, 0, "Bottom cut should be completely watertight")
        XCTAssertGreaterThan(healed.triangles.count, mesh.triangles.count)
    }

    func testObjectIsolatorRemovesFloorAndSmallFloatingIslands() {
        // Object triangles at y = 0.4..0.8 (6 triangles) + floor triangles at y = 0 (30 triangles tagged floor) + stray island (2 triangles)
        var verts: [SIMD3<Float>] = []
        var tris: [SIMD3<UInt32>] = []
        var classes: [UInt8] = []

        // 1. Floor grid at y = 0
        for i in 0..<24 {
            let base = UInt32(verts.count)
            let x = Float(i) * 0.2
            verts.append(SIMD3<Float>(x, 0, 0))
            verts.append(SIMD3<Float>(x + 0.18, 0, 0))
            verts.append(SIMD3<Float>(x, 0, 0.18))
            tris.append(SIMD3<UInt32>(base, base + 1, base + 2))
            classes.append(MeshSemanticClass.floor.rawValue)
        }

        // 2. Main object cluster at y = 0.5
        let objBase = UInt32(verts.count)
        verts.append(contentsOf: [
            SIMD3<Float>(0, 0.4, 0),
            SIMD3<Float>(0.3, 0.4, 0),
            SIMD3<Float>(0.3, 0.7, 0),
            SIMD3<Float>(0, 0.7, 0),
            SIMD3<Float>(0.15, 0.55, 0.25)
        ])
        for t in [
            SIMD3<UInt32>(objBase, objBase + 1, objBase + 2),
            SIMD3<UInt32>(objBase, objBase + 2, objBase + 3),
            SIMD3<UInt32>(objBase, objBase + 1, objBase + 4),
            SIMD3<UInt32>(objBase + 1, objBase + 2, objBase + 4),
            SIMD3<UInt32>(objBase + 2, objBase + 3, objBase + 4),
            SIMD3<UInt32>(objBase + 3, objBase, objBase + 4)
        ] {
            tris.append(t)
            classes.append(MeshSemanticClass.none.rawValue)
        }

        // 3. Tiny detached floating noise island
        let noiseBase = UInt32(verts.count)
        verts.append(contentsOf: [
            SIMD3<Float>(5, 1, 5),
            SIMD3<Float>(5.05, 1, 5),
            SIMD3<Float>(5, 1.05, 5)
        ])
        tris.append(SIMD3<UInt32>(noiseBase, noiseBase + 1, noiseBase + 2))
        classes.append(MeshSemanticClass.none.rawValue)

        var mesh = ScanMesh(vertices: verts, triangles: tris, faceClassifications: classes)
        mesh.ensureConsistentAttributes()

        var opts = IsolationOptions()
        opts.useVisionSubjectDetection = false
        opts.minComponentTriangles = 4

        let result = ObjectIsolator.isolate(
            mesh: mesh,
            options: opts,
            targetAnchor: SIMD3<Float>(0.15, 0.55, 0.1)
        )

        XCTAssertEqual(result.mesh.triangles.count, 6, "Only the 6 object triangles should survive isolation")
    }

    func testExportersWriteValidOBJSTLAndPLY() throws {
        var mesh = ScanMesh(
            vertices: [
                SIMD3<Float>(0, 0, 0),
                SIMD3<Float>(0.1, 0, 0),
                SIMD3<Float>(0, 0.1, 0)
            ],
            colors: [
                SIMD3<Float>(1, 0, 0),
                SIMD3<Float>(0, 1, 0),
                SIMD3<Float>(0, 0, 1)
            ],
            triangles: [SIMD3<UInt32>(0, 1, 2)]
        )
        mesh.ensureConsistentAttributes()

        let cloud = PointCloudData(points: [
            ColoredPoint(position: SIMD3<Float>(0, 0, 0), color: SIMD3<Float>(1, 0.5, 0.2))
        ])

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("LumaExportTests", isDirectory: true)
        let objURL = try ModelExporter.export(format: .obj, mesh: mesh, pointCloud: cloud, scanName: "Test Scan", directory: tmp)
        let stlURL = try ModelExporter.export(format: .stl, mesh: mesh, pointCloud: cloud, scanName: "Test Scan", directory: tmp)
        let plyURL = try ModelExporter.export(format: .ply, mesh: mesh, pointCloud: cloud, scanName: "Test Scan", directory: tmp)

        let objText = try String(contentsOf: objURL, encoding: .utf8)
        XCTAssertTrue(objText.contains("v 0.000000 0.000000 0.000000"))
        XCTAssertTrue(objText.contains("f 1//1 2//2 3//3"))

        let stlData = try Data(contentsOf: stlURL)
        XCTAssertEqual(stlData.count, 84 + 50, "Binary STL with 1 triangle must be exactly 134 bytes")

        let plyText = try String(contentsOf: plyURL, encoding: .utf8)
        XCTAssertTrue(plyText.hasPrefix("ply\nformat ascii 1.0"))
        XCTAssertTrue(plyText.contains("element vertex 1"))
    }
}
