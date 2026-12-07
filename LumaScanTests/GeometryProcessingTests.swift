import XCTest
import UIKit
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

    func testUVTextureBakerProducesNonWhiteFullCoverageAtlas() throws {
        // Textured wall patch facing +Z toward a synthetic blue-green camera keyframe
        let verts: [SIMD3<Float>] = [
            SIMD3<Float>(-0.2, -0.2, 0),
            SIMD3<Float>(0.2, -0.2, 0),
            SIMD3<Float>(0.2, 0.2, 0),
            SIMD3<Float>(-0.2, 0.2, 0)
        ]
        let tris: [SIMD3<UInt32>] = [
            SIMD3<UInt32>(0, 1, 2),
            SIMD3<UInt32>(0, 2, 3)
        ]
        var mesh = ScanMesh(vertices: verts, triangles: tris)
        mesh.ensureConsistentAttributes()

        // Create a solid deep-teal 64x64 CGImage
        let w = 64, h = 64
        var raw = [UInt8](repeating: 0, count: w * h * 4)
        for p in stride(from: 0, to: raw.count, by: 4) {
            raw[p] = 20; raw[p + 1] = 110; raw[p + 2] = 135; raw[p + 3] = 255
        }
        let ctx = CGContext(
            data: &raw,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        let cgImage = ctx.makeImage()!

        let camToWorld = simd_float4x4(
            SIMD4<Float>(1, 0, 0, 0),
            SIMD4<Float>(0, 1, 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(0, 0, 0.8, 1)
        )
        let intrinsics = simd_float3x3(
            SIMD3<Float>(60, 0, 0),
            SIMD3<Float>(0, 60, 0),
            SIMD3<Float>(32, 32, 1)
        )
        let kfID = UUID()
        let kf = KeyframeRecord(
            id: kfID,
            imageFilename: "\(kfID.uuidString).jpg",
            timestamp: 1.0,
            transformMatrix: KeyframeRecord.flatten(camToWorld),
            intrinsics: KeyframeRecord.flatten(intrinsics),
            imageWidth: w,
            imageHeight: h,
            sharpnessScore: 30.0,
            cameraPosition: [0, 0, 0.8]
        )

        let baked = UVTextureBaker.unwrapAndBake(
            mesh: mesh,
            keyframes: [kf],
            imagesByID: [kfID: cgImage],
            depthMapsByID: [:],
            fallbackCloud: PointCloudData(),
            atlasSize: 512,
            isDarkScan: false
        )

        XCTAssertTrue(baked.mesh.hasUVs)
        let jpegData = try XCTUnwrap(baked.textureJPEG)
        let atlasImg = try XCTUnwrap(UIImage(data: jpegData)?.cgImage)
        XCTAssertEqual(atlasImg.width, 512)

        // Verify average color of baked atlas is close to teal (no gray/white sentinel fill!)
        var checkBytes = [UInt8](repeating: 0, count: 512 * 512 * 4)
        let outCtx = CGContext(
            data: &checkBytes,
            width: 512,
            height: 512,
            bitsPerComponent: 8,
            bytesPerRow: 512 * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        outCtx.draw(atlasImg, in: CGRect(x: 0, y: 0, width: 512, height: 512))
        XCTAssertLessThan(Int(checkBytes[0]), 60, "Red channel must reflect teal scene, not white-gray sentinel specs")
    }

    @MainActor
    func testScanStoreBatchDeleteAndDeleteAll() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("LumaStoreDeleteTests_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = ScanStore(baseDirectory: tmp)

        var mesh = ScanMesh(
            vertices: [SIMD3<Float>(0, 0, 0), SIMD3<Float>(0.1, 0, 0), SIMD3<Float>(0, 0.1, 0)],
            triangles: [SIMD3<UInt32>(0, 1, 2)]
        )
        mesh.ensureConsistentAttributes()

        var ids: [UUID] = []
        for idx in 0..<3 {
            let id = UUID()
            ids.append(id)
            let meta = ScanMetadata(
                id: id,
                name: "Scan \(idx)",
                createdAt: Date(),
                updatedAt: Date(),
                mode: .object,
                vertexCount: 3,
                triangleCount: 1,
                pointCount: 0,
                coverageScore: 0.9,
                boundingBoxMin: .zero,
                boundingBoxMax: SIMD3<Float>(0.1, 0.1, 0),
                targetAnchorPosition: nil,
                isIsolated: false,
                hasHealedCuts: false,
                healPassCount: 0,
                hasWorldMap: false
            )
            try store.saveNewScan(
                metadata: meta,
                mesh: mesh,
                pointCloud: PointCloudData(),
                keyframes: [],
                keyframeImages: [:],
                worldMap: nil,
                thumbnailData: nil
            )
        }

        XCTAssertEqual(store.scans.count, 3)
        store.deleteScans(Set([ids[0], ids[1]]))
        XCTAssertEqual(store.scans.count, 1)
        XCTAssertEqual(store.scans.first?.id, ids[2])

        store.deleteAllScans()
        XCTAssertEqual(store.scans.count, 0)
    }

    func testPlanarFlattenAndSimplifyCleansWobblyWallWhilePreservingDetail() {
        var verts: [SIMD3<Float>] = []
        var tris: [SIMD3<UInt32>] = []
        let cols = 15
        for j in 0..<cols {
            for i in 0..<cols {
                let x = Float(i) * 0.10
                let z = Float(j) * 0.10
                let isSpire = (i == 12 && j == 7)
                let ripple = (i > 0 && i < cols - 1 && j > 0 && j < cols - 1)
                    ? sin(Float(i) * 1.9 + Float(j) * 2.3) * 0.009
                    : 0.0
                verts.append(SIMD3<Float>(x, isSpire ? 0.26 : ripple, z))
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

        let origWallAbsY = mesh.vertices
            .filter { $0.x > 0.15 && $0.x < 0.85 && $0.z > 0.15 && $0.z < 1.15 }
            .map { abs($0.y) }
        let origMeanRipple = origWallAbsY.reduce(0, +) / Float(max(1, origWallAbsY.count))

        var opts = SimplifyOptions()
        opts.flattenPlanarSurfaces = true
        opts.flattenStrength = 0.90
        opts.smoothMicroRipples = true
        opts.targetReductionRatio = 0.45
        opts.detailPreservation = 0.85

        let (cleaned, report) = AdaptiveMeshSimplifier.cleanAndSimplify(mesh, options: opts)

        XCTAssertGreaterThanOrEqual(report.flatRegionsFlattened, 1, "Should detect and flatten the noisy wall region")
        XCTAssertLessThan(cleaned.triangles.count, mesh.triangles.count, "Should simplify flat surface triangles")

        let newWallAbsY = cleaned.vertices
            .filter { $0.x > 0.15 && $0.x < 0.85 && $0.z > 0.15 && $0.z < 1.15 }
            .map { abs($0.y) }
        let newMeanRipple = newWallAbsY.reduce(0, +) / Float(max(1, newWallAbsY.count))
        XCTAssertLessThan(newMeanRipple, origMeanRipple * 0.45, "Flattened wall should have substantially less ripple")

        let maxPeakY = cleaned.vertices.map(\.y).max() ?? 0
        XCTAssertGreaterThan(maxPeakY, 0.20, "High-curvature spire detail must be preserved")
    }

    func testObjectFocusVolumeRejectsDistantRoomBackground() {
        let tsdf = SparseTSDFVolume(voxelSize: 0.02, truncationMultiplier: 2.2)
        let w = 24, h = 24
        let fx: Float = 24, fy: Float = 24
        let intrinsics = simd_float3x3(
            SIMD3<Float>(fx, 0, 0),
            SIMD3<Float>(0, fy, 0),
            SIMD3<Float>(Float(w) * 0.5, Float(h) * 0.5, 1)
        )
        let camToWorld = simd_float4x4(
            SIMD4<Float>(1, 0, 0, 0),
            SIMD4<Float>(0, 1, 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(0, 0, 0.5, 1)
        )
        // Left half sees centered mug at z = 0.5m (world z = 0), right half sees distant wall at z = 2.6m (world z = -2.1)
        var depths = [Float](repeating: 0, count: w * h)
        for dy in 0..<h {
            for dx in 0..<w {
                depths[dy * w + dx] = dx < w / 2 ? 0.50 : 2.60
            }
        }

        let center = SIMD3<Float>(0, 0, 0)
        tsdf.integrateSyntheticDepthMap(depths: depths, width: w, height: h, cameraTransform: camToWorld, intrinsics: intrinsics, focusCenter: center, focusRadius: 0.55)
        tsdf.integrateSyntheticDepthMap(depths: depths, width: w, height: h, cameraTransform: camToWorld, intrinsics: intrinsics, focusCenter: center, focusRadius: 0.55)

        let mesh = tsdf.extractMesh(minWeight: 1.0, applyTaubinSmoothing: false)
        XCTAssertFalse(mesh.isEmpty, "Centered object surface inside focus radius must be reconstructed")
        let minZ = mesh.vertices.map(\.z).min() ?? 0
        XCTAssertGreaterThan(minZ, -0.70, "Distant room wall beyond focusRadius must be rejected")
    }

    func testCurvedCylinderIsProtectedFromPlanarFlattening() {
        var verts: [SIMD3<Float>] = []
        var tris: [SIMD3<UInt32>] = []
        let segs = 24
        let rings = 8
        let radius: Float = 0.045
        for r in 0..<rings {
            let y = Float(r) * 0.015
            for s in 0..<segs {
                let a = (Float(s) / Float(segs)) * Float.pi * 2.0
                verts.append(SIMD3<Float>(cos(a) * radius, y, sin(a) * radius))
            }
        }
        for r in 0..<(rings - 1) {
            for s in 0..<segs {
                let nextS = (s + 1) % segs
                let a = UInt32(r * segs + s)
                let b = UInt32(r * segs + nextS)
                let c = UInt32((r + 1) * segs + s)
                let d = UInt32((r + 1) * segs + nextS)
                tris.append(SIMD3<UInt32>(a, c, b))
                tris.append(SIMD3<UInt32>(b, c, d))
            }
        }
        var mug = ScanMesh(vertices: verts, triangles: tris)
        mug.ensureConsistentAttributes()

        var opts = SimplifyOptions()
        opts.flattenPlanarSurfaces = true
        opts.flattenStrength = 0.95
        opts.targetReductionRatio = 0.25
        opts.detailPreservation = 0.85

        let (cleaned, report) = AdaptiveMeshSimplifier.cleanAndSimplify(mug, options: opts)
        XCTAssertEqual(report.flatRegionsFlattened, 0, "Curved small mug must NOT trigger planar wall flattening")
        let meanR = cleaned.vertices.reduce(Float(0)) { $0 + hypot($1.x, $1.z) } / Float(max(1, cleaned.vertices.count))
        XCTAssertEqual(meanR, radius, accuracy: 0.008, "Curved mug radius must remain intact")
    }

    func testObjectIsolatorKeepsCenteredSmallObjectOverGiantDistantWall() {
        var verts: [SIMD3<Float>] = []
        var tris: [SIMD3<UInt32>] = []
        var classes: [UInt8] = []

        // Giant distant background cluster (450+ triangles at x = 1.8m, marked unclassified so only scoring distinguishes it)
        let wallCols = 16
        let wallBase = UInt32(verts.count)
        for j in 0..<wallCols {
            for i in 0..<wallCols {
                verts.append(SIMD3<Float>(1.8, Float(j) * 0.12, Float(i) * 0.12 - 0.8))
            }
        }
        for j in 0..<(wallCols - 1) {
            for i in 0..<(wallCols - 1) {
                let a = wallBase + UInt32(j * wallCols + i)
                let b = wallBase + UInt32(j * wallCols + i + 1)
                let c = wallBase + UInt32((j + 1) * wallCols + i)
                let d = wallBase + UInt32((j + 1) * wallCols + i + 1)
                tris.append(SIMD3<UInt32>(a, c, b))
                tris.append(SIMD3<UInt32>(b, c, d))
                classes.append(MeshSemanticClass.none.rawValue)
                classes.append(MeshSemanticClass.none.rawValue)
            }
        }

        // Small centered object near targetAnchor = (0, 0.45, 0) with 32 triangles
        let objBase = UInt32(verts.count)
        for k in 0..<16 {
            let a = (Float(k) / 16.0) * Float.pi * 2.0
            verts.append(SIMD3<Float>(cos(a) * 0.05, 0.40, sin(a) * 0.05))
            verts.append(SIMD3<Float>(cos(a) * 0.05, 0.50, sin(a) * 0.05))
        }
        for k in 0..<16 {
            let nk = (k + 1) % 16
            let b0 = objBase + UInt32(k * 2)
            let t0 = b0 + 1
            let b1 = objBase + UInt32(nk * 2)
            let t1 = b1 + 1
            tris.append(SIMD3<UInt32>(b0, t0, b1))
            tris.append(SIMD3<UInt32>(b1, t0, t1))
            classes.append(MeshSemanticClass.none.rawValue)
            classes.append(MeshSemanticClass.none.rawValue)
        }

        var mesh = ScanMesh(vertices: verts, triangles: tris, faceClassifications: classes)
        mesh.ensureConsistentAttributes()

        var opts = IsolationOptions()
        opts.removeFloor = false
        opts.removeWalls = false
        opts.useVisionSubjectDetection = false
        opts.keepLargestComponentOnly = true
        opts.minComponentTriangles = 12

        let isolated = ObjectIsolator.isolate(mesh: mesh, options: opts, targetAnchor: SIMD3<Float>(0, 0.45, 0))
        XCTAssertEqual(isolated.mesh.triangles.count, 32, "Centered object should win over huge distant background cluster")
        let maxX = isolated.mesh.vertices.map(\.x).max() ?? 0
        XCTAssertLessThan(maxX, 0.25, "Distant wall at x=1.8m must not be kept as primary object")
    }

    func testArchitecturalPlaneSnapFlattensDetectedWall() {
        var verts: [SIMD3<Float>] = []
        var tris: [SIMD3<UInt32>] = []
        let cols = 14
        for j in 0..<cols {
            for i in 0..<cols {
                let x = Float(i) * 0.12
                let y = Float(j) * 0.12
                let z = sin(Float(i) * 1.4 + Float(j) * 1.7) * 0.015
                verts.append(SIMD3<Float>(x, y, z))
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
        let beforeMeanZ = mesh.vertices.map { abs($0.z) }.reduce(0, +) / Float(mesh.vertices.count)

        let planeTransform = simd_float4x4(
            SIMD4<Float>(1, 0, 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(0, 1, 0, 0),
            SIMD4<Float>(0.78, 0.78, 0, 1)
        )
        let wallPlane = DetectedPlane(
            center: SIMD3<Float>(0.78, 0.78, 0),
            normal: SIMD3<Float>(0, 0, 1),
            extent: SIMD2<Float>(1.8, 1.8),
            classification: MeshSemanticClass.wall.rawValue,
            transformMatrix: KeyframeRecord.flatten(planeTransform)
        )

        let snapped = AdaptiveMeshSimplifier.snapArchitecturalPlanes(&mesh, planes: [wallPlane], strength: 0.90)
        XCTAssertEqual(snapped, 1)
        let afterMeanZ = mesh.vertices.map { abs($0.z) }.reduce(0, +) / Float(mesh.vertices.count)
        XCTAssertLessThan(afterMeanZ, beforeMeanZ * 0.35, "Detected architectural wall plane should flatten wobbly wall noise")
    }

    @MainActor
    func testScanStoreSaveIdempotentByID() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("LumaStoreIdempotentTests_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let storeDir = tmp.appendingPathComponent("Store", isDirectory: true)
        let store = ScanStore(baseDirectory: storeDir)
        let dummyUSDZ = tmp.appendingPathComponent("source.usdz")
        try Data([0x50, 0x4B, 0x03, 0x04]).write(to: dummyUSDZ)

        var mesh = ScanMesh(
            vertices: [SIMD3<Float>(0, 0, 0), SIMD3<Float>(0.1, 0, 0), SIMD3<Float>(0, 0.1, 0)],
            triangles: [SIMD3<UInt32>(0, 1, 2)]
        )
        mesh.ensureConsistentAttributes()

        let fixedID = UUID()
        _ = try store.savePhotogrammetryScan(scanID: fixedID, name: "Mug", usdzSourceURL: dummyUSDZ, mesh: mesh, thumbnailData: nil, textureData: nil)
        _ = try store.savePhotogrammetryScan(scanID: fixedID, name: "Mug", usdzSourceURL: dummyUSDZ, mesh: mesh, thumbnailData: nil, textureData: nil)

        XCTAssertEqual(store.scans.count, 1, "Saving with the same scanID must not duplicate cards in the library")
        XCTAssertNotNil(store.nativeUSDZURL(for: fixedID))
    }
}
