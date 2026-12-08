import XCTest
import simd
@testable import LumaScan

final class LiveMeasurementTests: XCTestCase {

    func testDoorwayOpeningDetectionMeasuresWidthHeightAndArea() {
        let w = 48
        let h = 36
        // Background room seen through the open doorway at 3.8 m
        var grid = [Float](repeating: 3.8, count: w * h)

        // Flanking jamb walls (cols < 16 and cols >= 32), top header (rows < 6), floor sill (rows >= 32) at 2.0 m
        for y in 0..<h {
            for x in 0..<w {
                if x < 16 || x >= 32 || y < 6 || y >= 32 {
                    grid[y * w + x] = 2.0
                }
            }
        }

        let target = LiveMeasurementAnalyzer.analyzeCrosshairDepth(
            depths: grid,
            width: w,
            height: h,
            fxNorm: 0.78,
            fyNorm: 1.04,
            cxNorm: 0.5,
            cyNorm: 0.5,
            cameraTransform: matrix_identity_float4x4
        )

        XCTAssertNotNil(target)
        XCTAssertEqual(target?.kind, .doorway)
        XCTAssertEqual(target?.widthMeters ?? 0, 0.68, accuracy: 0.12)
        XCTAssertEqual(target?.heightMeters ?? 0, 1.92, accuracy: 0.25)
        XCTAssertEqual(target?.areaSqMeters ?? 0, (target?.widthMeters ?? 0) * (target?.heightMeters ?? 0), accuracy: 0.01)
        XCTAssertEqual(target?.cornerScreenPoints.count, 4)
    }

    func testStaircaseDetectionFromPlanes() {
        var planes: [MeasuredPlaneInput] = []
        for step in 0..<4 {
            let y = Float(step) * 0.18
            let z = -1.50 - Float(step) * 0.28
            var t = matrix_identity_float4x4
            t.columns.3 = SIMD4<Float>(0, y, z, 1)
            planes.append(
                MeasuredPlaneInput(
                    id: UUID(),
                    center: SIMD3<Float>(0, y, z),
                    normal: SIMD3<Float>(0, 1, 0),
                    extent: SIMD2<Float>(1.10, 0.28),
                    classification: 0,
                    transform: t
                )
            )
        }

        let stairs = LiveMeasurementAnalyzer.detectStairsFromPlanes(
            planes,
            cameraTransform: matrix_identity_float4x4
        )
        XCTAssertNotNil(stairs)
        XCTAssertEqual(stairs?.stepCount, 4)
        XCTAssertEqual(stairs?.avgRiserMeters ?? 0, 0.18, accuracy: 0.01)
        XCTAssertEqual(stairs?.avgTreadMeters ?? 0, 0.28, accuracy: 0.01)
        XCTAssertEqual(stairs?.slopeAngleDeg ?? 0, 32.7, accuracy: 0.8)
        XCTAssertEqual(stairs?.widthMeters ?? 0, 1.10, accuracy: 0.05)
    }

    func testCornerDihedralAngleComputation() {
        let wallA = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(-0.2, 0, -2.0),
            normal: SIMD3<Float>(0, 0, 1),
            extent: SIMD2<Float>(1.5, 2.2),
            classification: 1,
            transform: matrix_identity_float4x4
        )
        let wallB = MeasuredPlaneInput(
            id: UUID(),
            center: SIMD3<Float>(0.2, 0, -2.0),
            normal: SIMD3<Float>(1, 0, 0),
            extent: SIMD2<Float>(1.5, 2.2),
            classification: 1,
            transform: matrix_identity_float4x4
        )

        let corner = LiveMeasurementAnalyzer.detectCornerAngle(
            planes: [wallA, wallB],
            cameraTransform: matrix_identity_float4x4
        )
        XCTAssertNotNil(corner)
        XCTAssertEqual(corner?.angleDegrees ?? 0, 90.0, accuracy: 0.5)
    }

    func testPinnedLaserTapeAnglesAnd3DPolygonArea() {
        // 2m x 1m rectangle tilted onto a ramp (0.8 vertical, 0.6 Z -> hypot = 1.0m)
        let pts = [
            PinnedPoint(worldPosition: SIMD3<Float>(0, 0, 0)),
            PinnedPoint(worldPosition: SIMD3<Float>(2, 0, 0)),
            PinnedPoint(worldPosition: SIMD3<Float>(2, 0.8, 0.6)),
            PinnedPoint(worldPosition: SIMD3<Float>(0, 0.8, 0.6))
        ]

        let summary = LiveMeasurementAnalyzer.computePinnedSummary(points: pts, closePolygon: true)
        XCTAssertTrue(summary.isClosedPolygon)
        XCTAssertEqual(summary.segments.count, 4)
        XCTAssertEqual(summary.totalLengthMeters, 6.0, accuracy: 0.005)
        XCTAssertEqual(summary.polygonAreaSqMeters ?? 0, 2.0, accuracy: 0.005)
        XCTAssertEqual(summary.vertexAngles.count, 4)
        for v in summary.vertexAngles {
            XCTAssertEqual(v.angleDegrees, 90.0, accuracy: 0.2)
            XCTAssertNotEqual(v.prev.id, v.vertex.id)
            XCTAssertNotEqual(v.next.id, v.vertex.id)
        }
    }

    func testMetricAndImperialUnitFormatting() {
        XCTAssertEqual(MeasurementUnit.metric.formatLength(0.824), "82.4 cm")
        XCTAssertEqual(MeasurementUnit.metric.formatLength(2.156), "2.16 m")
        XCTAssertEqual(MeasurementUnit.metric.formatArea(1.754), "1.75 m²")

        XCTAssertEqual(MeasurementUnit.imperial.formatLength(0.254), "10.0 in")
        XCTAssertEqual(MeasurementUnit.imperial.formatLength(1.8288), "6' 0\"")
        XCTAssertEqual(MeasurementUnit.imperial.formatArea(1.0), "10.8 ft²")
    }

    func testDoorwayFrameThicknessAllVerticesAnd90DegreeSquareFlag() {
        let w = 48
        let h = 36
        var grid = [Float](repeating: 3.8, count: w * h)

        // Outer wall face at 1.85m, doorway jamb reveal depth at 2.00m (15 cm thick doorframe!)
        for y in 0..<h {
            for x in 0..<w {
                if x < 14 || x >= 34 {
                    grid[y * w + x] = 1.85
                } else if x < 16 || x >= 32 || y < 6 || y >= 32 {
                    grid[y * w + x] = 2.00
                }
            }
        }

        let target = LiveMeasurementAnalyzer.analyzeCrosshairDepth(
            depths: grid,
            width: w,
            height: h,
            fxNorm: 0.78,
            fyNorm: 1.04,
            cxNorm: 0.5,
            cyNorm: 0.5,
            cameraTransform: matrix_identity_float4x4
        )

        XCTAssertNotNil(target)
        XCTAssertEqual(target?.kind, .doorway)
        XCTAssertEqual(target?.thicknessMeters ?? 0, 0.15, accuracy: 0.03)
        XCTAssertEqual(target?.edgeLengthsMeters.count, 4)
        XCTAssertEqual(target?.cornerAnglesDeg.count, 4)
        XCTAssertEqual(target?.worldCorners.count, 4)
        XCTAssertTrue(target?.isSquare90 ?? false, "Rectangular doorway vertices should flag 90° SQUARE")
    }
}
