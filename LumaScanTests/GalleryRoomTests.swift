import UIKit
import XCTest
import simd
@testable import LumaScan

final class GalleryRoomTests: XCTestCase {

    func testBuildCustomRectangularRoomDimensionsAndWalls() {
        let space = GalleryRoomBuilder.buildCustomRectangularRoom(
            name: "South Wing",
            widthMeters: 5.0,
            lengthMeters: 4.0,
            ceilingHeightMeters: 3.0
        )

        XCTAssertEqual(space.name, "South Wing")
        XCTAssertEqual(space.walls.count, 4)
        XCTAssertEqual(space.boundingWidthMeters, 5.0, accuracy: 0.01)
        XCTAssertEqual(space.boundingLengthMeters, 4.0, accuracy: 0.01)
        XCTAssertEqual(space.floorAreaSqMeters, 20.0, accuracy: 0.05)
        XCTAssertEqual(space.ceilingHeightMeters, 3.0, accuracy: 0.01)

        // All wall inward normals point roughly toward room center (0, 0)
        for wall in space.walls {
            let toOrigin = SIMD2<Float>(0, 0) - wall.center2D
            XCTAssertGreaterThan(simd_dot(wall.inwardNormal2D, toOrigin), 0.1)
        }
    }

    func testBuildCleanRoomMergesNoisyCoplanarWallFragments() {
        let floor = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(0, -1.2, 0),
            normal: SIMD3<Float>(0, 1, 0),
            extent: SIMD2<Float>(4.0, 3.0),
            classification: MeshSemanticClass.floor.rawValue,
            transform: matrix_identity_float4x4
        )
        let ceil = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(0, 1.6, 0),
            normal: SIMD3<Float>(0, -1, 0),
            extent: SIMD2<Float>(4.0, 3.0),
            classification: MeshSemanticClass.ceiling.rawValue,
            transform: matrix_identity_float4x4
        )

        // Two noisy overlapping fragments on North wall + 1 East wall + 1 West wall
        let fragN1 = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(-0.9, 0.2, -1.8),
            normal: SIMD3<Float>(0.02, 0, 1),
            extent: SIMD2<Float>(2.0, 2.7),
            classification: MeshSemanticClass.wall.rawValue,
            transform: matrix_identity_float4x4
        )
        let fragN2 = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(0.9, 0.2, -1.82),
            normal: SIMD3<Float>(-0.02, 0, 1),
            extent: SIMD2<Float>(2.0, 2.7),
            classification: MeshSemanticClass.wall.rawValue,
            transform: matrix_identity_float4x4
        )
        let wallE = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(2.0, 0.2, 0),
            normal: SIMD3<Float>(-1, 0, 0.03),
            extent: SIMD2<Float>(3.4, 2.7),
            classification: MeshSemanticClass.wall.rawValue,
            transform: matrix_identity_float4x4
        )
        let wallW = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(-2.0, 0.2, 0),
            normal: SIMD3<Float>(1, 0, -0.02),
            extent: SIMD2<Float>(3.4, 2.7),
            classification: MeshSemanticClass.wall.rawValue,
            transform: matrix_identity_float4x4
        )

        let clean = GalleryRoomBuilder.buildCleanRoom(
            name: "Scanned Loft",
            from: [floor, ceil, fragN1, fragN2, wallE, wallW]
        )

        XCTAssertEqual(clean.walls.count, 3, "Two coplanar North fragments should merge into 1 flat wall alongside E and W walls")
        XCTAssertEqual(clean.ceilingHeightMeters, 2.8, accuracy: 0.05)
        XCTAssertEqual(clean.walls.map(\.label), ["Wall A", "Wall B", "Wall C"])
        XCTAssertGreaterThan(clean.totalWallLengthMeters, 9.0)
    }

    func testGalleryRoomStorePersistsMultipleSpacesAndArtImages() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GalleryRoomStoreTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = GalleryRoomStore(baseDirectory: tempDir)
        var space = GalleryRoomBuilder.buildCustomRectangularRoom(
            name: "Sculpture Hall",
            widthMeters: 6.0,
            lengthMeters: 5.0,
            ceilingHeightMeters: 3.2
        )

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
        let img = renderer.image { ctx in
            UIColor.brown.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        let photoID = UUID()
        store.saveArtImage(img, for: photoID)

        space.artworks.append(
            GalleryPlacedArt(
                id: UUID(),
                wallID: space.walls[0].id,
                title: "Horizon",
                photoID: photoID,
                horizontalOffsetMeters: 2.5,
                centerHeightMeters: 1.5,
                widthMeters: 1.2,
                heightMeters: 0.9,
                frameStyleRaw: ArtFrameStyle.galleryBlack.rawValue
            )
        )
        store.saveSpaces([space])

        let loaded = store.loadSpaces()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].name, "Sculpture Hall")
        XCTAssertEqual(loaded[0].artworks.count, 1)
        XCTAssertNotNil(store.loadArtImage(for: photoID))

        // Delete space cleans up both space and orphaned JPEG
        store.deleteSpace(space.id)
        XCTAssertTrue(store.loadSpaces().isEmpty)
        let remainingJpg = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "jpg" }
        XCTAssertTrue(remainingJpg.isEmpty)
    }

    func testFloorHeightIgnoresTablesAndBuildsStraightEdgeObstructions() {
        let floor = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(0, -1.2, 0),
            normal: SIMD3<Float>(0, 1, 0),
            extent: SIMD2<Float>(4.0, 3.5),
            classification: MeshSemanticClass.floor.rawValue,
            transform: matrix_identity_float4x4
        )
        let ceil = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(0, 1.6, 0),
            normal: SIMD3<Float>(0, -1, 0),
            extent: SIMD2<Float>(4.0, 3.5),
            classification: MeshSemanticClass.ceiling.rawValue,
            transform: matrix_identity_float4x4
        )
        let table = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(-0.4, -0.45, -0.3), // 0.75m above floor
            normal: SIMD3<Float>(0, 1, 0),
            extent: SIMD2<Float>(1.4, 0.8),
            classification: MeshSemanticClass.none.rawValue, // Unclassified table must NOT become floor!
            transform: matrix_identity_float4x4
        )
        let stool = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(0.9, -0.75, 0.4), // 0.45m above floor
            normal: SIMD3<Float>(0, 1, 0),
            extent: SIMD2<Float>(0.5, 0.5),
            classification: MeshSemanticClass.seat.rawValue,
            transform: matrix_identity_float4x4
        )
        let wallN = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(0, 0.2, -1.8),
            normal: SIMD3<Float>(0, 0, 1),
            extent: SIMD2<Float>(4.0, 2.8),
            classification: MeshSemanticClass.wall.rawValue,
            transform: matrix_identity_float4x4
        )
        let wallE = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(2.0, 0.2, 0),
            normal: SIMD3<Float>(-1, 0, 0),
            extent: SIMD2<Float>(3.5, 2.8),
            classification: MeshSemanticClass.wall.rawValue,
            transform: matrix_identity_float4x4
        )

        let clean = GalleryRoomBuilder.buildCleanRoom(
            name: "Studio with Desk",
            from: [floor, ceil, table, stool, wallN, wallE]
        )

        XCTAssertEqual(clean.ceilingHeightMeters, 2.8, accuracy: 0.05)
        XCTAssertEqual(clean.obstructions.count, 2)
        let heights = clean.obstructions.map(\.heightMeters).sorted()
        XCTAssertEqual(heights[0], 0.45, accuracy: 0.03)
        XCTAssertEqual(heights[1], 0.75, accuracy: 0.03)
    }
}
