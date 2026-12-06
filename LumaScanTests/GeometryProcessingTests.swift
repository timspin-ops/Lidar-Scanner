import XCTest
import simd
@testable import LumaScan

final class GeometryProcessingTests: XCTestCase {

    func testSpatialVoxelGridDeduplicatesAndFiltersOutliers() {
        let grid = SpatialVoxelGrid(voxelSize: 0.01)

        for x in 0..<10 {
            for y in 0..<10 {
                let pos = SIMD3<Float>(Float(x) * 0.01 + 0.002, Float(y) * 0.01 + 0.002, 0.002)
                grid.insert(position: pos, color: SIMD3<Float>(0.2, 0.8, 0.9), confidence: 0.9)
                grid.insert(position: pos + SIMD3<Float>(0.001, 0, 0), color: SIMD3<Float>(0.2, 0.8, 0.9), confidence: 0.9)
            }
        }
        grid.insert(position: SIMD3<Float>(4.0, 4.0, 4.0), color: SIMD3<Float>(1, 0, 0), confidence: 0.4)

        let cloud = grid.extractPointCloud(minObservations: 1, applyOutlierFilter: true)
        XCTAssertFalse(cloud.points.contains(where: { $0.position.x > 3.0 }), "Isolated flying pixel should be filtered out")
        XCTAssertEqual(cloud.count, 100)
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
        let vertices: [SIMD3<Float>] = [
            SIMD3<Float>(0, 0, 0),
            SIMD3<Float>(1, 0, 0),
            SIMD3<Float>(1, 0, 1),
            SIMD3<Float>(0, 0, 1),
            SIMD3<Float>(0, 1, 0),
            SIMD3<Float>(1, 1, 0),
            SIMD3<Float>(1, 1, 1),
            SIMD3<Float>(0, 1, 1)
        ]
        let tris: [SIMD3<UInt32>] = [
            SIMD3<UInt32>(3, 2, 6), SIMD3<UInt32>(3, 6, 7),
            SIMD3<UInt32>(2, 1, 5), SIMD3<UInt32>(2, 5, 6),
            SIMD3<UInt32>(1, 0, 4), SIMD3<UInt32>(1, 4, 5),
            SIMD3<UInt32>(0, 3, 7), SIMD3<UInt32>(0, 7, 4),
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
        var verts: [SIMD3<Float>] = []
        var tris: [SIMD3<UInt32>] = []
        var classes: [UInt8] = []

        for i in 0..<24 {
            let base = UInt32(verts.count)
            let x = Float(i) * 0.2
            verts.append(SIMD3<Float>(x, 0, 0))
            verts.append(SIMD3<Float>(x + 0.18, 0, 0))
            verts.append(SIMD3<Float>(x, 0, 0.18))
            tris.append(SIMD3<UInt32>(base, base + 1, base + 2))
            classes.append(MeshSemanticClass.floor.rawValue)
        }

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

    func testSparseTSDFVolumeReconstructsWatertightSphere() {
        let tsdf = SparseTSDFVolume(voxelSize: 0.02, truncationMultiplier: 3.0)
        let w = 48
        let h = 48
        let fx: Float = 45.0
        let fy: Float = 45.0
        let intrinsics = simd_float3x3(
            SIMD3<Float>(fx, 0, 0),
            SIMD3<Float>(0, fy, 0),
            SIMD3<Float>(Float(w) / 2.0, Float(h) / 2.0, 1)
        )
        let radius: Float = 0.16

        let eyes: [(SIMD3<Float>, SIMD3<Float>)] = [
            (SIMD3<Float>(0, 0, 0.55), SIMD3<Float>(0, 1, 0)),
            (SIMD3<Float>(0, 0, -0.55), SIMD3<Float>(0, 1, 0)),
            (SIMD3<Float>(0.55, 0, 0), SIMD3<Float>(0, 1, 0)),
            (SIMD3<Float>(-0.55, 0, 0), SIMD3<Float>(0, 1, 0)),
            (SIMD3<Float>(0, 0.55, 0), SIMD3<Float>(0, 0, -1)),
            (SIMD3<Float>(0, -0.55, 0), SIMD3<Float>(0, 0, 1))
        ]

        for (eye, up) in eyes {
            let fwd = simd_normalize(-eye)
            let right = simd_normalize(simd_cross(fwd, up))
            let trueUp = simd_cross(right, fwd)
            let camToWorld = simd_float4x4(
                SIMD4<Float>(right.x, right.y, right.z, 0),
                SIMD4<Float>(trueUp.x, trueUp.y, trueUp.z, 0),
                SIMD4<Float>(-fwd.x, -fwd.y, -fwd.z, 0),
                SIMD4<Float>(eye.x, eye.y, eye.z, 1)
            )

            var depths = [Float](repeating: 0, count: w * h)
            for dy in 0..<h {
                for dx in 0..<w {
                    let xC = (Float(dx) - Float(w) / 2.0) / fx
                    let yC = -((Float(dy) - Float(h) / 2.0) / fy)
                    let dirCam = simd_normalize(SIMD3<Float>(xC, yC, -1.0))
                    let dirWorld4 = camToWorld * SIMD4<Float>(dirCam.x, dirCam.y, dirCam.z, 0)
                    let dirW = SIMD3<Float>(dirWorld4.x, dirWorld4.y, dirWorld4.z)

                    let b = simd_dot(eye, dirW)
                    let c = simd_dot(eye, eye) - radius * radius
                    let disc = b * b - c
                    if disc >= 0 {
                        let tHit = -b - sqrt(disc)
                        if tHit > 0.05 {
                            depths[dy * w + dx] = tHit * (-dirCam.z)
                        }
                    }
                }
            }

            // Integrate twice per angle to establish confident TSDF surface weights
            tsdf.integrateSyntheticDepthMap(depths: depths, width: w, height: h, cameraTransform: camToWorld, intrinsics: intrinsics)
            tsdf.integrateSyntheticDepthMap(depths: depths, width: w, height: h, cameraTransform: camToWorld, intrinsics: intrinsics)
        }

        let mesh = tsdf.extractMesh(minWeight: 1.4, applyTaubinSmoothing: false)
        XCTAssertGreaterThan(mesh.triangles.count, 80, "TSDF Marching Cubes must extract dense sphere surface")
        XCTAssertEqual(MeshHealer.countBoundaryEdges(triangles: mesh.triangles), 0, "Extracted TSDF sphere should be closed/watertight")

        let avgRadius = mesh.vertices.reduce(Float(0)) { $0 + simd_length($1) } / Float(mesh.vertices.count)
        XCTAssertEqual(avgRadius, radius, accuracy: 0.025, "Reconstructed sphere radius should match synthetic ground truth")

        let avgOutwardDot = zip(mesh.vertices, mesh.normals).reduce(Float(0)) { acc, pair in
            acc + simd_dot(simd_normalize(pair.0), pair.1)
        } / Float(mesh.vertices.count)
        XCTAssertGreaterThan(avgOutwardDot, 0.85, "Marching Cubes normals must face outward")
    }

    func testAdaptiveMeshSimplifierPreservesCurvatureDetail() {
        // Build an 8x8 flat grid + a peaked pyramid spire (non-flat feature)
        var verts: [SIMD3<Float>] = []
        var tris: [SIMD3<UInt32>] = []
        let cols = 7
        for j in 0..<cols {
            for i in 0..<cols {
                let x = Float(i) * 0.1
                let z = Float(j) * 0.1
                let isPeak = (i == 3 && j == 3)
                verts.append(SIMD3<Float>(x, isPeak ? 0.25 : 0.0, z))
            }
        }
        for j in 0..<(cols - 1) {
            for i in 0..<(cols - 1) {
                let a = UInt32(j * cols + i)
                let b = UInt32(j * cols + i + 1)
                let c = UInt32((j + 1) * cols + i)
                let d = UInt32((j + 1) * cols + i + 1)
                tris.append(SIMD3<UInt32>(a, c, b))
                tris.append(SIMD3<UInt32>(b, c, d))
            }
        }

        var mesh = ScanMesh(vertices: verts, triangles: tris)
        mesh.ensureConsistentAttributes()
        let simplified = AdaptiveMeshSimplifier.simplify(mesh, targetMaxTriangles: 28, maxGeometricError: 0.02, preserveBoundary: true)

        XCTAssertLessThan(simplified.triangles.count, mesh.triangles.count)
        XCTAssertGreaterThanOrEqual(simplified.triangles.count, 8)
        let maxHeight = simplified.vertices.map(\.y).max() ?? 0
        XCTAssertGreaterThan(maxHeight, 0.20, "High-curvature peak should be preserved over flat plane vertices")
    }

    func testUVTextureBakerAndV2MeshSerialization() throws {
        let verts: [SIMD3<Float>] = [
            SIMD3<Float>(0, 0, 0),
            SIMD3<Float>(0.5, 0, 0),
            SIMD3<Float>(0.5, 0.5, 0),
            SIMD3<Float>(0, 0.5, 0)
        ]
        let tris: [SIMD3<UInt32>] = [
            SIMD3<UInt32>(0, 1, 2),
            SIMD3<UInt32>(0, 2, 3)
        ]
        var mesh = ScanMesh(vertices: verts, triangles: tris)
        mesh.ensureConsistentAttributes()

        let unwrapped = UVTextureBaker.unwrapPlanarCharts(mesh: mesh, atlasSize: 1024)
        XCTAssertTrue(unwrapped.hasUVs)
        for uv in unwrapped.uvs {
            XCTAssertGreaterThanOrEqual(uv.x, 0.0)
            XCTAssertLessThanOrEqual(uv.x, 1.0)
            XCTAssertGreaterThanOrEqual(uv.y, 0.0)
            XCTAssertLessThanOrEqual(uv.y, 1.0)
        }

        let data = unwrapped.encodeBinary()
        let decoded = try ScanMesh.decodeBinary(data)
        XCTAssertTrue(decoded.hasUVs)
        XCTAssertEqual(decoded.uvs.count, unwrapped.uvs.count)
        XCTAssertEqual(decoded.triangles, unwrapped.triangles)
    }
}
