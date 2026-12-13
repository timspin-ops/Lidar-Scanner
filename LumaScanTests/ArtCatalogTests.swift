import UIKit
import XCTest
import simd
@testable import LumaScan

final class ArtCatalogTests: XCTestCase {

    func testCatalogStorePersistsSwapsAndCleansOrphanedImages() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WallwrightCatalogTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ArtCatalogStore(baseDirectory: tempDir)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 64))
        let redImg = renderer.image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 48, height: 64))
        }
        let blueImg = renderer.image { ctx in
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 48, height: 64))
        }

        let itemID = UUID()
        let scanTime = Date(timeIntervalSince1970: 1_700_000_000)
        let item = CatalogArtworkItem(
            id: itemID,
            title: "Red Square",
            artist: "M. Kline",
            artworkDate: "2024",
            notes: "North light wall",
            roomName: "Living Room",
            wallLabel: "Wall A",
            widthMeters: 0.40,
            heightMeters: 0.50,
            mapPosition2D: SIMD2<Float>(0, -1.8),
            captureQualityScore: 0.85,
            createdAt: scanTime,
            scannedAt: scanTime,
            source: "Walk Scan"
        )
        let wall = CatalogWallSegment(
            id: UUID(),
            label: "Wall A",
            roomName: "Living Room",
            start2D: SIMD2<Float>(-2, -1.8),
            end2D: SIMD2<Float>(2, -1.8),
            normal2D: SIMD2<Float>(0, 1)
        )

        let saved = store.mergeSession(items: [item], images: [itemID: redImg], walls: [wall])
        XCTAssertEqual(saved.items.count, 1)
        XCTAssertEqual(saved.items[0].artist, "M. Kline")
        XCTAssertEqual(saved.items[0].artworkDate, "2024")
        XCTAssertEqual(saved.items[0].notes, "North light wall")
        XCTAssertEqual(saved.items[0].scannedAt.timeIntervalSince1970, 1_700_000_000, accuracy: 1.0)
        XCTAssertEqual(saved.walls.count, 1)
        XCTAssertNotNil(store.loadImage(for: itemID))

        // Swap photo in-place & confirm deleteRoom removes items, walls & JPEG cleanly
        store.saveImage(blueImg, for: itemID, overwrite: true)
        XCTAssertNotNil(store.loadImage(for: itemID))

        store.deleteRoom("Living Room")
        let afterDelete = store.loadDocument()
        XCTAssertTrue(afterDelete.items.isEmpty)
        XCTAssertTrue(afterDelete.walls.isEmpty)
        let remainingJpgs = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "jpg" }
        XCTAssertTrue(remainingJpgs.isEmpty)
    }

    func testWallClusteringLabelsWallsSequentiallyAndScoresFrontality() {
        var clusters: [LiveWallCluster] = []
        let w1 = ArtCatalogScanManager.upsertWallCluster(
            clusters: &clusters,
            center: SIMD3<Float>(-0.5, 1.4, -2.0),
            normal: SIMD3<Float>(0, 0, 1),
            halfWidth: 0.8
        )
        let w1Again = ArtCatalogScanManager.upsertWallCluster(
            clusters: &clusters,
            center: SIMD3<Float>(0.6, 1.4, -2.04),
            normal: SIMD3<Float>(0.02, 0, 1),
            halfWidth: 0.8
        )
        let w2 = ArtCatalogScanManager.upsertWallCluster(
            clusters: &clusters,
            center: SIMD3<Float>(2.0, 1.4, 0.0),
            normal: SIMD3<Float>(-1, 0, 0),
            halfWidth: 1.0
        )

        XCTAssertEqual(w1, "Wall A")
        XCTAssertEqual(w1Again, "Wall A")
        XCTAssertEqual(w2, "Wall B")
        XCTAssertEqual(clusters.count, 2)

        let cornersClean = [
            SIMD2<Float>(0.2, 0.2), SIMD2<Float>(0.8, 0.2),
            SIMD2<Float>(0.8, 0.8), SIMD2<Float>(0.2, 0.8)
        ]
        let frontScore = ArtCatalogScanManager.computeCaptureQuality(
            wallNormal: SIMD3<Float>(0, 0, 1),
            camForward: SIMD3<Float>(0, 0, -1),
            distance: 1.5,
            screenCornersPortrait: cornersClean,
            confidence: 0.95
        )
        let obliqueScore = ArtCatalogScanManager.computeCaptureQuality(
            wallNormal: SIMD3<Float>(0, 0, 1),
            camForward: SIMD3<Float>(0.8, 0, -0.4),
            distance: 3.5,
            screenCornersPortrait: cornersClean,
            confidence: 0.70
        )
        XCTAssertGreaterThan(frontScore, obliqueScore)
    }

    func testCatalogPDFExporterSupportsAllLayoutsPerPageWithWallMap() {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 80, height: 100))
        let img = renderer.image { ctx in
            UIColor.brown.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 80, height: 100))
        }
        var items: [CatalogArtworkItem] = []
        var imageMap: [UUID: UIImage] = [:]
        for i in 0..<6 {
            let id = UUID()
            imageMap[id] = img
            items.append(
                CatalogArtworkItem(
                    id: id,
                    title: "Work \(i + 1)",
                    artist: "Studio",
                    artworkDate: "2024",
                    notes: "",
                    roomName: "Gallery",
                    wallLabel: i < 3 ? "Wall A" : "Wall B",
                    widthMeters: 0.45,
                    heightMeters: 0.60,
                    mapPosition2D: SIMD2<Float>(Float(i) * 0.5 - 1.2, -1.6),
                    captureQualityScore: 0.9,
                    createdAt: Date(),
                    source: "Walk Scan"
                )
            )
        }
        let walls = [
            CatalogWallSegment(id: UUID(), label: "Wall A", roomName: "Gallery", start2D: SIMD2<Float>(-2, -1.6), end2D: SIMD2<Float>(2, -1.6), normal2D: SIMD2<Float>(0, 1)),
            CatalogWallSegment(id: UUID(), label: "Wall B", roomName: "Gallery", start2D: SIMD2<Float>(2, -1.6), end2D: SIMD2<Float>(2, 1.6), normal2D: SIMD2<Float>(-1, 0))
        ]

        for layout in CatalogExportPerPage.allCases {
            let pdf = ArtCatalogPDFExporter.generateCatalogPDF(
                items: items,
                walls: walls,
                images: imageMap,
                perPage: layout,
                unit: .inches,
                includeWallMap: true,
                catalogTitle: "House Collection"
            )
            XCTAssertGreaterThan(pdf.count, 500)
            XCTAssertEqual(String(data: pdf.prefix(4), encoding: .ascii), "%PDF")
        }
    }
}
