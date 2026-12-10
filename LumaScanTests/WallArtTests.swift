import UIKit
import XCTest
import simd
@testable import LumaScan

final class WallArtTests: XCTestCase {

    private func projectCameraPointToPortraitNorm(
        _ pCam: SIMD3<Float>,
        fxNorm: Float = 0.78,
        fyNorm: Float = 1.04,
        cxNorm: Float = 0.5,
        cyNorm: Float = 0.5
    ) -> SIMD2<Float> {
        let depth = -pCam.z
        let u = (pCam.x * fxNorm / depth) + cxNorm
        let v = (-pCam.y * fyNorm / depth) + cyNorm
        return SIMD2<Float>(1.0 - v, u)
    }

    func testSinglePaintingVisionPlusLiDARMeasuresSixByEightInches() {
        let w = 48
        let h = 36
        let wallDepth: Float = 1.60
        let depths = [Float](repeating: wallDepth, count: w * h)

        let fxNorm: Float = 0.78
        let fyNorm: Float = 1.04
        let halfW: Float = 0.1524 * 0.5 // 6 in = 0.1524 m
        let halfH: Float = 0.2032 * 0.5 // 8 in = 0.2032 m

        let nxL = 0.5 - (halfW * fyNorm / wallDepth)
        let nxR = 0.5 + (halfW * fyNorm / wallDepth)
        let nyT = 0.5 - (halfH * fxNorm / wallDepth)
        let nyB = 0.5 + (halfH * fxNorm / wallDepth)

        let rect = VisionRectInput(
            topLeft: SIMD2<Float>(nxL, nyT),
            topRight: SIMD2<Float>(nxR, nyT),
            bottomRight: SIMD2<Float>(nxR, nyB),
            bottomLeft: SIMD2<Float>(nxL, nyB),
            confidence: 0.95
        )

        let results = WallArtAnalyzer.measureVisionRectangles(
            rects: [rect],
            depths: depths,
            width: w,
            height: h,
            planes: [],
            fxNorm: fxNorm,
            fyNorm: fyNorm,
            cxNorm: 0.5,
            cyNorm: 0.5,
            cameraTransform: matrix_identity_float4x4,
            timestamp: 1.0
        )

        XCTAssertEqual(results.count, 1)
        let art = results[0]
        XCTAssertEqual(art.widthMeters, 0.1524, accuracy: 0.008)
        XCTAssertEqual(art.heightMeters, 0.2032, accuracy: 0.008)
        XCTAssertEqual(ArtMeasurementUnit.inches.formatDimensions(width: art.widthMeters, height: art.heightMeters), "6.0\" × 8.0\"")
    }

    func testMultiplePaintingsSimultaneousDetectionAndNestedFrameDeduplication() {
        let w = 48
        let h = 36
        let wallDepth: Float = 1.80
        let depths = [Float](repeating: wallDepth, count: w * h)
        let fxNorm: Float = 0.78
        let fyNorm: Float = 1.04

        func makeRect(centerXCam: Float, centerYCam: Float, widthM: Float, heightM: Float) -> VisionRectInput {
            let tl = projectCameraPointToPortraitNorm(SIMD3<Float>(centerXCam - heightM * 0.5, centerYCam - widthM * 0.5, -wallDepth))
            let tr = projectCameraPointToPortraitNorm(SIMD3<Float>(centerXCam - heightM * 0.5, centerYCam + widthM * 0.5, -wallDepth))
            let br = projectCameraPointToPortraitNorm(SIMD3<Float>(centerXCam + heightM * 0.5, centerYCam + widthM * 0.5, -wallDepth))
            let bl = projectCameraPointToPortraitNorm(SIMD3<Float>(centerXCam + heightM * 0.5, centerYCam - widthM * 0.5, -wallDepth))
            return VisionRectInput(topLeft: tl, topRight: tr, bottomRight: br, bottomLeft: bl, confidence: 0.90)
        }

        // 3 separate paintings across the wall + 1 nested inner mat inside the center painting
        let leftPainting = makeRect(centerXCam: 0.0, centerYCam: -0.58, widthM: 0.2032, heightM: 0.2540)   // 8 x 10 in
        let centerOuter = makeRect(centerXCam: 0.0, centerYCam: 0.0, widthM: 0.4064, heightM: 0.5080)      // 16 x 20 in
        let centerInnerMat = makeRect(centerXCam: 0.0, centerYCam: 0.0, widthM: 0.28, heightM: 0.36)       // inner mat (should deduplicate)
        let rightPainting = makeRect(centerXCam: 0.0, centerYCam: 0.58, widthM: 0.1524, heightM: 0.2032)   // 6 x 8 in

        let detected = WallArtAnalyzer.measureVisionRectangles(
            rects: [leftPainting, centerInnerMat, centerOuter, rightPainting],
            depths: depths,
            width: w,
            height: h,
            planes: [],
            fxNorm: fxNorm,
            fyNorm: fyNorm,
            cxNorm: 0.5,
            cyNorm: 0.5,
            cameraTransform: matrix_identity_float4x4,
            timestamp: 2.0
        )

        XCTAssertEqual(detected.count, 3, "Should detect all 3 paintings simultaneously while deduplicating the inner mat")
        let sortedByArea = detected.sorted { $0.areaSqMeters < $1.areaSqMeters }
        XCTAssertEqual(sortedByArea[0].widthMeters, 0.1524, accuracy: 0.012)
        XCTAssertEqual(sortedByArea[1].widthMeters, 0.2032, accuracy: 0.012)
        XCTAssertEqual(sortedByArea[2].widthMeters, 0.4064, accuracy: 0.015)
    }

    func testObliqueWallAnglePlaneIntersectionPreservesTrueDimensions() {
        let w = 48
        let h = 36
        let fxNorm: Float = 0.78
        let fyNorm: Float = 1.04

        // Vertical wall tilted 25 deg yaw in front of the camera at Z = -1.8 m
        let theta: Float = 25.0 * (.pi / 180.0)
        let wallCenter = SIMD3<Float>(0, 0, -1.8)
        let wallNormal = simd_normalize(SIMD3<Float>(0, sinf(theta), cosf(theta)))
        let rightAxis = simd_normalize(SIMD3<Float>(0, cosf(theta), -sinf(theta)))
        let downAxis = SIMD3<Float>(1, 0, 0) // Portrait downward axis in unproject space

        var depths = [Float](repeating: 0, count: w * h)
        for gy in 0..<h {
            let ny = (Float(gy) + 0.5) / Float(h)
            for gx in 0..<w {
                let nx = (Float(gx) + 0.5) / Float(w)
                let ray = WallArtAnalyzer.rayDirectionPortraitNormalized(
                    nx: nx, ny: ny, fxNorm: fxNorm, fyNorm: fyNorm, cxNorm: 0.5, cyNorm: 0.5,
                    cameraTransform: matrix_identity_float4x4
                )
                if let t = WallArtAnalyzer.intersectRayWithPlane(
                    rayOrigin: .zero, rayDir: ray, planePoint: wallCenter, planeNormal: wallNormal
                ) {
                    let hit = ray * t
                    depths[gy * w + gx] = -hit.z
                }
            }
        }

        // Physical 30cm x 40cm painting placed on that oblique wall
        let trueW: Float = 0.30
        let trueH: Float = 0.40
        let wTL = wallCenter - rightAxis * (trueW * 0.5) - downAxis * (trueH * 0.5)
        let wTR = wallCenter + rightAxis * (trueW * 0.5) - downAxis * (trueH * 0.5)
        let wBR = wallCenter + rightAxis * (trueW * 0.5) + downAxis * (trueH * 0.5)
        let wBL = wallCenter - rightAxis * (trueW * 0.5) + downAxis * (trueH * 0.5)

        let rect = VisionRectInput(
            topLeft: projectCameraPointToPortraitNorm(wTL),
            topRight: projectCameraPointToPortraitNorm(wTR),
            bottomRight: projectCameraPointToPortraitNorm(wBR),
            bottomLeft: projectCameraPointToPortraitNorm(wBL),
            confidence: 0.93
        )

        let detected = WallArtAnalyzer.measureVisionRectangles(
            rects: [rect],
            depths: depths,
            width: w,
            height: h,
            planes: [],
            fxNorm: fxNorm,
            fyNorm: fyNorm,
            cxNorm: 0.5,
            cyNorm: 0.5,
            cameraTransform: matrix_identity_float4x4,
            timestamp: 3.0
        )

        XCTAssertEqual(detected.count, 1)
        XCTAssertEqual(detected[0].widthMeters, trueW, accuracy: 0.025)
        XCTAssertEqual(detected[0].heightMeters, trueH, accuracy: 0.025)
    }

    func testTemporalReconciliationPreservesLockedReplacementArtworks() {
        let lockedID = UUID()
        var locked = DetectedArtwork(
            id: lockedID,
            indexLabel: "ART 1",
            worldCenter: SIMD3<Float>(-0.3, 0, -1.6),
            worldNormal: SIMD3<Float>(0, 0, 1),
            worldCorners: [],
            screenCorners: [SIMD2<Float>(0.2, 0.3), SIMD2<Float>(0.4, 0.3), SIMD2<Float>(0.4, 0.5), SIMD2<Float>(0.2, 0.5)],
            widthMeters: 0.20,
            heightMeters: 0.25,
            areaSqMeters: 0.05,
            distanceMeters: 1.6,
            confidence: 0.9,
            lastSeenTimestamp: 1.0,
            isLocked: true,
            hasReplacementArt: true,
            frameStyle: .warmOak,
            sizePreset: .size8x10,
            scaleMultiplier: 1.1
        )
        locked.screenCorners = [SIMD2<Float>(0.2, 0.3), SIMD2<Float>(0.4, 0.3), SIMD2<Float>(0.4, 0.5), SIMD2<Float>(0.2, 0.5)]

        let volatileOld = DetectedArtwork(
            id: UUID(),
            indexLabel: "ART 2",
            worldCenter: SIMD3<Float>(0.4, 0, -1.6),
            worldNormal: SIMD3<Float>(0, 0, 1),
            worldCorners: [],
            screenCorners: [SIMD2<Float>(0.6, 0.3), SIMD2<Float>(0.8, 0.3), SIMD2<Float>(0.8, 0.5), SIMD2<Float>(0.6, 0.5)],
            widthMeters: 0.15,
            heightMeters: 0.20,
            areaSqMeters: 0.03,
            distanceMeters: 1.6,
            confidence: 0.8,
            lastSeenTimestamp: 1.0
        )

        // Advance well past holdGrace (1.2s) with zero incoming detections
        let reconciled = WallArtAnalyzer.reconcileDetections(
            existing: [locked, volatileOld],
            incoming: [],
            timestamp: 10.0,
            holdGrace: 1.2
        )

        XCTAssertEqual(reconciled.count, 1)
        XCTAssertEqual(reconciled[0].id, lockedID)
        XCTAssertTrue(reconciled[0].hasReplacementArt)
        XCTAssertEqual(reconciled[0].frameStyle, .warmOak)
        XCTAssertEqual(reconciled[0].sizePreset, .size8x10)
    }

    func testArtMeasurementUnitsAndPointInQuadHitTesting() {
        XCTAssertEqual(ArtMeasurementUnit.inches.formatLength(0.1524), "6.0\"")
        XCTAssertEqual(ArtMeasurementUnit.centimeters.formatDimensions(width: 0.1524, height: 0.2032), "15.2 × 20.3 cm")
        XCTAssertEqual(ArtMeasurementUnit.feetInches.formatLength(0.6096), "2' 0\"")

        let preset = StandardCanvasSize.size6x8.dimensionsMeters(matchingAspectOf: 0.15, height: 0.20)
        XCTAssertNotNil(preset)
        XCTAssertEqual(preset?.x ?? 0, 0.1524, accuracy: 0.0005)
        XCTAssertEqual(preset?.y ?? 0, 0.2032, accuracy: 0.0005)

        let quad = [
            SIMD2<Float>(0.2, 0.2),
            SIMD2<Float>(0.6, 0.2),
            SIMD2<Float>(0.6, 0.7),
            SIMD2<Float>(0.2, 0.7)
        ]
        XCTAssertTrue(WallArtAnalyzer.pointInQuad(SIMD2<Float>(0.4, 0.45), quad: quad))
        XCTAssertFalse(WallArtAnalyzer.pointInQuad(SIMD2<Float>(0.85, 0.45), quad: quad))
    }

    func testRejectsClutterSmallerThanFourByFourInchesInAutoMode() {
        let w = 48
        let h = 36
        let wallDepth: Float = 1.60
        let depths = [Float](repeating: wallDepth, count: w * h)

        // Small wall outlet / switch plate (~2.5 in x 3.0 in -> 0.0635m x 0.0762m)
        let smallW: Float = 0.0635
        let smallH: Float = 0.0762
        let smallRect = VisionRectInput(
            topLeft: projectCameraPointToPortraitNorm(SIMD3<Float>(-smallH * 0.5, -smallW * 0.5, -wallDepth)),
            topRight: projectCameraPointToPortraitNorm(SIMD3<Float>(-smallH * 0.5, smallW * 0.5, -wallDepth)),
            bottomRight: projectCameraPointToPortraitNorm(SIMD3<Float>(smallH * 0.5, smallW * 0.5, -wallDepth)),
            bottomLeft: projectCameraPointToPortraitNorm(SIMD3<Float>(smallH * 0.5, -smallW * 0.5, -wallDepth)),
            confidence: 0.92
        )

        let autoDetected = WallArtAnalyzer.measureVisionRectangles(
            rects: [smallRect],
            depths: depths,
            width: w,
            height: h,
            planes: [],
            timestamp: 1.0
        )
        XCTAssertTrue(autoDetected.isEmpty, "Auto mode must filter clutter smaller than 4x4 inches")

        let countedDetected = WallArtAnalyzer.measureVisionRectangles(
            rects: [smallRect],
            depths: depths,
            width: w,
            height: h,
            planes: [],
            timestamp: 1.0,
            minDimensionMeters: 0.06
        )
        XCTAssertEqual(countedDetected.count, 1, "Explicit count mode may allow sub-4in items if selected among top N")
    }

    func testMaxAutoCountSelectsLargestArtworksAndDropsClutter() {
        func fakeArt(xScreen: Float, width: Float, height: Float) -> DetectedArtwork {
            DetectedArtwork(
                id: UUID(),
                indexLabel: "ART",
                worldCenter: SIMD3<Float>(xScreen - 0.5, 0, -1.6),
                worldNormal: SIMD3<Float>(0, 0, 1),
                worldCorners: [],
                screenCorners: [
                    SIMD2<Float>(xScreen - 0.05, 0.3),
                    SIMD2<Float>(xScreen + 0.05, 0.3),
                    SIMD2<Float>(xScreen + 0.05, 0.5),
                    SIMD2<Float>(xScreen - 0.05, 0.5)
                ],
                widthMeters: width,
                heightMeters: height,
                areaSqMeters: width * height,
                distanceMeters: 1.6,
                confidence: 0.9,
                lastSeenTimestamp: 1.0
            )
        }

        let candidates = [
            fakeArt(xScreen: 0.1, width: 0.10, height: 0.10), // small clutter
            fakeArt(xScreen: 0.3, width: 0.30, height: 0.40), // large 1
            fakeArt(xScreen: 0.5, width: 0.50, height: 0.60), // large 2
            fakeArt(xScreen: 0.7, width: 0.12, height: 0.12), // small clutter
            fakeArt(xScreen: 0.9, width: 0.40, height: 0.50)  // large 3
        ]

        let filtered = WallArtAnalyzer.reconcileDetections(
            existing: [],
            incoming: candidates,
            timestamp: 2.0,
            maxAutoCount: 3
        )

        XCTAssertEqual(filtered.count, 3)
        let areas = filtered.map(\.areaSqMeters).sorted()
        XCTAssertEqual(areas[0], 0.12, accuracy: 0.001)
        XCTAssertEqual(areas[1], 0.20, accuracy: 0.001)
        XCTAssertEqual(areas[2], 0.30, accuracy: 0.001)
    }

    func testDismissedCentersAndNeighborGapCalculation() {
        let w = 48
        let h = 36
        let wallDepth: Float = 1.60
        let depths = [Float](repeating: wallDepth, count: w * h)

        let leftRect = VisionRectInput(
            topLeft: projectCameraPointToPortraitNorm(SIMD3<Float>(-0.10, -0.35, -wallDepth)),
            topRight: projectCameraPointToPortraitNorm(SIMD3<Float>(-0.10, -0.15, -wallDepth)),
            bottomRight: projectCameraPointToPortraitNorm(SIMD3<Float>(0.10, -0.15, -wallDepth)),
            bottomLeft: projectCameraPointToPortraitNorm(SIMD3<Float>(0.10, -0.35, -wallDepth)),
            confidence: 0.95
        )
        let rightRect = VisionRectInput(
            topLeft: projectCameraPointToPortraitNorm(SIMD3<Float>(-0.10, 0.15, -wallDepth)),
            topRight: projectCameraPointToPortraitNorm(SIMD3<Float>(-0.10, 0.35, -wallDepth)),
            bottomRight: projectCameraPointToPortraitNorm(SIMD3<Float>(0.10, 0.35, -wallDepth)),
            bottomLeft: projectCameraPointToPortraitNorm(SIMD3<Float>(0.10, 0.15, -wallDepth)),
            confidence: 0.95
        )

        let detected = WallArtAnalyzer.measureVisionRectangles(
            rects: [leftRect, rightRect],
            depths: depths,
            width: w,
            height: h,
            planes: [],
            timestamp: 1.0
        )
        XCTAssertEqual(detected.count, 2)

        // Adjacent 20cm wide frames centered at -0.25m and +0.25m => edge-to-edge gap ~0.30m
        let gaps = WallArtAnalyzer.computeNeighborGaps(artworks: detected)
        XCTAssertEqual(gaps.count, 1)
        XCTAssertEqual(gaps[0].gapMeters, 0.30, accuracy: 0.03)

        // Dismissing left frame prevents it from reappearing
        let afterDismiss = WallArtAnalyzer.measureVisionRectangles(
            rects: [leftRect, rightRect],
            depths: depths,
            width: w,
            height: h,
            planes: [],
            timestamp: 2.0,
            dismissedCenters: [detected[0].worldCenter]
        )
        XCTAssertEqual(afterDismiss.count, 1)
    }

    func testWallArtGroupStorePersistsThreeNamedGroupsAndPhotos() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LumaScanGroupTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = WallArtGroupStore(baseDirectory: tempDir)
        let initial = store.loadGroups()
        XCTAssertEqual(initial.count, 3)
        XCTAssertTrue(initial.allSatisfy { $0.isEmpty })

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
        let img1 = renderer.image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        let img2 = renderer.image { ctx in
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        let img3 = renderer.image { ctx in
            UIColor.green.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }

        let updatedGroups = [
            ArtPhotoGroup(index: 0, name: "Family", photos: [TrayPhoto(id: UUID(), image: img1), TrayPhoto(id: UUID(), image: img2)]),
            ArtPhotoGroup(index: 1, name: "Pets", photos: [TrayPhoto(id: UUID(), image: img3)]),
            ArtPhotoGroup(index: 2, name: "Abstract", photos: [])
        ]
        store.saveGroups(updatedGroups)

        let reloaded = WallArtGroupStore(baseDirectory: tempDir).loadGroups()
        XCTAssertEqual(reloaded.count, 3)
        XCTAssertEqual(reloaded[0].name, "Family")
        XCTAssertEqual(reloaded[0].photos.count, 2)
        XCTAssertEqual(reloaded[1].name, "Pets")
        XCTAssertEqual(reloaded[1].photos.count, 1)
        XCTAssertEqual(reloaded[2].name, "Abstract")
        XCTAssertTrue(reloaded[2].isEmpty)

        // Verify orphan cleanup removes removed image files
        let shrunkGroups = [
            ArtPhotoGroup(index: 0, name: "Family", photos: [reloaded[0].photos[0]]),
            ArtPhotoGroup(index: 1, name: "Pets", photos: []),
            ArtPhotoGroup(index: 2, name: "Abstract", photos: [])
        ]
        store.saveGroups(shrunkGroups)
        let jpgFiles = try FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "jpg" }
        XCTAssertEqual(jpgFiles.count, 1)
    }

    func testNonLiDARFallbackUsesVerticalARPlaneAnchorAndLayoutTemplates() {
        let wallDepth: Float = 1.80
        var planeTransform = matrix_identity_float4x4
        planeTransform.columns.3 = SIMD4<Float>(0, 0, -wallDepth, 1)
        let verticalWall = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(0, 0, -wallDepth),
            normal: SIMD3<Float>(0, 0, 1),
            extent: SIMD2<Float>(3.0, 2.5),
            classification: MeshSemanticClass.wall.rawValue,
            transform: planeTransform
        )

        // 16 x 20 in painting on vertical plane with EMPTY LiDAR depth grid (`depths: []`)
        let wM: Float = 0.4064
        let hM: Float = 0.5080
        let rect = VisionRectInput(
            topLeft: projectCameraPointToPortraitNorm(SIMD3<Float>(-hM * 0.5, -wM * 0.5, -wallDepth)),
            topRight: projectCameraPointToPortraitNorm(SIMD3<Float>(-hM * 0.5, wM * 0.5, -wallDepth)),
            bottomRight: projectCameraPointToPortraitNorm(SIMD3<Float>(hM * 0.5, wM * 0.5, -wallDepth)),
            bottomLeft: projectCameraPointToPortraitNorm(SIMD3<Float>(hM * 0.5, -wM * 0.5, -wallDepth)),
            confidence: 0.94
        )

        let measured = WallArtAnalyzer.measureVisionRectangles(
            rects: [rect],
            depths: [],
            width: 0,
            height: 0,
            planes: [verticalWall],
            timestamp: 1.0
        )

        XCTAssertEqual(measured.count, 1)
        XCTAssertEqual(measured[0].widthMeters, wM, accuracy: 0.015)
        XCTAssertEqual(measured[0].heightMeters, hM, accuracy: 0.015)

        // Layout template slot validation
        let triptych = GalleryWallLayoutTemplate.triptych.slotDefinitions()
        XCTAssertEqual(triptych.count, 3)
        XCTAssertEqual(GalleryWallLayoutTemplate.grid2x2.slotDefinitions().count, 4)
        XCTAssertEqual(GalleryWallLayoutTemplate.heroFlanked.slotDefinitions().count, 3)
        XCTAssertGreaterThan(triptych[2].dx, triptych[1].dx)
        XCTAssertLessThan(triptych[0].dx, triptych[1].dx)
    }

    func testNailGuideHardwareDropAndDualDRingSpacing() {
        let art = DetectedArtwork(
            id: UUID(),
            indexLabel: "ART 1",
            worldCenter: SIMD3<Float>(0, 1.45, -1.8), // center 1.45m above floorY = 0
            worldNormal: SIMD3<Float>(0, 0, 1),
            worldCorners: [],
            screenCorners: [],
            widthMeters: 0.40,
            heightMeters: 0.50, // top edge is at 1.45 + 0.25 = 1.70m above floor
            areaSqMeters: 0.20,
            distanceMeters: 1.8,
            confidence: 0.95,
            lastSeenTimestamp: 1.0
        )

        // Sawtooth: 0.04m below 1.70m top -> nail height = 1.66m
        let sawtooth = WallArtStudioManager.computeNailGuideMetrics(
            for: art,
            hardware: .sawtooth,
            requestedDropMeters: 0.04,
            floorY: 0.0
        )
        XCTAssertEqual(sawtooth.nailCount, 1)
        XCTAssertNil(sawtooth.dualNailSpacingMeters)
        XCTAssertEqual(sawtooth.nailHeightFromFloorMeters ?? 0, 1.66, accuracy: 0.002)
        XCTAssertEqual(sawtooth.normalizedYFractionFromTop, 0.08, accuracy: 0.002)

        // Picture wire: 0.10m drop -> nail height = 1.60m
        let wire = WallArtStudioManager.computeNailGuideMetrics(
            for: art,
            hardware: .wire,
            requestedDropMeters: 0.10,
            floorY: 0.0
        )
        XCTAssertEqual(wire.nailCount, 1)
        XCTAssertEqual(wire.nailHeightFromFloorMeters ?? 0, 1.60, accuracy: 0.002)

        // 2 D-Rings: 2 nails inset cleanly across 0.40m frame width
        let dRings = WallArtStudioManager.computeNailGuideMetrics(
            for: art,
            hardware: .dRings,
            requestedDropMeters: 0.05,
            floorY: 0.0
        )
        XCTAssertEqual(dRings.nailCount, 2)
        XCTAssertNotNil(dRings.dualNailSpacingMeters)
        XCTAssertEqual(dRings.dualNailSpacingMeters ?? 0, 0.29, accuracy: 0.02)
        XCTAssertEqual(dRings.nailHeightFromFloorMeters ?? 0, 1.65, accuracy: 0.002)
    }

    func testGroupStoreSupportsTenPhotosAndActualSizeMode() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WallwrightTenGroupTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = WallArtGroupStore(baseDirectory: tempDir)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32))
        let img = renderer.image { ctx in
            UIColor.orange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        let photos = (0..<10).map { _ in TrayPhoto(id: UUID(), image: img) }
        store.saveGroups([
            ArtPhotoGroup(index: 0, name: "Gallery Ten", photos: photos),
            ArtPhotoGroup(index: 1, name: "Group 2", photos: []),
            ArtPhotoGroup(index: 2, name: "Group 3", photos: [])
        ])
        let reloaded = WallArtGroupStore(baseDirectory: tempDir).loadGroups()
        XCTAssertEqual(reloaded[0].photos.count, 10)

        var art = DetectedArtwork(
            id: UUID(),
            indexLabel: "ART 1",
            worldCenter: SIMD3<Float>(0, 1.4, -1.8),
            worldNormal: SIMD3<Float>(0, 0, 1),
            worldCorners: [],
            screenCorners: [],
            widthMeters: 0.30,
            heightMeters: 0.40,
            areaSqMeters: 0.12,
            distanceMeters: 1.8,
            confidence: 0.95,
            lastSeenTimestamp: 1.0,
            hasReplacementArt: true,
            sizePreset: .matchDetected,
            replacementImageAspectRatio: 1.5,
            photoActualWidthMeters: 0.60
        )
        XCTAssertEqual(art.displayWidthMeters, 0.30, accuracy: 0.001)
        XCTAssertEqual(art.displayHeightMeters, 0.40, accuracy: 0.001)

        art.sizePreset = .photoActual
        XCTAssertEqual(art.displayWidthMeters, 0.60, accuracy: 0.001)
        XCTAssertEqual(art.displayHeightMeters, 0.40, accuracy: 0.001)
    }

    func testPrintableHangingReportGeneratesValidPDFWithRoomLayout() {
        let space = GalleryRoomBuilder.buildCustomRectangularRoom(
            name: "Main Gallery",
            widthMeters: 4.5,
            lengthMeters: 3.8,
            ceilingHeightMeters: 2.8
        )
        let pdf = WallArtHangingReportGenerator.generateGalleryRoomReportPDF(
            space: space,
            artImages: [:],
            unit: .inches,
            hardware: .sawtooth,
            nailDropMeters: ArtHangingHardware.sawtooth.defaultDropMeters
        )
        XCTAssertGreaterThan(pdf.count, 500)
        let header = String(data: pdf.prefix(4), encoding: .ascii)
        XCTAssertEqual(header, "%PDF")
    }
}
