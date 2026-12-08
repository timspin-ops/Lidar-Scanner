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
}
