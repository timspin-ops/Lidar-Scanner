import CoreImage
import Foundation
import UIKit
import Vision
import simd

struct TapSegmentResult {
    let visionRect: VisionRectInput
    let rectObservation: VNRectangleObservation?
    let isNonRectangular: Bool
    let usedInnerFrame: Bool
}

/// Tap-targeted artwork segmentation supporting:
/// 1) Nested framed art (selecting Inside Frame opening vs Outer Frame edge),
/// 2) Non-rectangular/circular/sculptural art via Vision Foreground Instance Mask (`iOS 17+`),
/// 3) Wall-contrast region-grow fallback for irregular flat art flush on walls.
enum ArtTapSegmenter {

    static func segmentAtTap(
        pixelBuffer: CVPixelBuffer,
        portraitTapTopLeft: SIMD2<Float>,
        dimensionBasis: ArtDimensionBasis
    ) -> TapSegmentResult? {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .right, options: [:])

        let rectReq = VNDetectRectanglesRequest()
        rectReq.maximumObservations = 12
        rectReq.minimumConfidence = 0.55
        rectReq.minimumSize = 0.05
        rectReq.minimumAspectRatio = 0.22
        rectReq.quadratureTolerance = 22.0

        var rectObsMatches: [(obs: VNRectangleObservation, rect: VisionRectInput, area: Float)] = []
        if (try? handler.perform([rectReq])) != nil, let results = rectReq.results {
            for obs in results {
                let r = VisionRectInput(
                    topLeft: SIMD2<Float>(Float(obs.topLeft.x), Float(1.0 - obs.topLeft.y)),
                    topRight: SIMD2<Float>(Float(obs.topRight.x), Float(1.0 - obs.topRight.y)),
                    bottomRight: SIMD2<Float>(Float(obs.bottomRight.x), Float(1.0 - obs.bottomRight.y)),
                    bottomLeft: SIMD2<Float>(Float(obs.bottomLeft.x), Float(1.0 - obs.bottomLeft.y)),
                    confidence: obs.confidence
                )
                let quad = [r.topLeft, r.topRight, r.bottomRight, r.bottomLeft]
                if WallArtAnalyzer.pointInQuad(portraitTapTopLeft, quad: quad) {
                    let w = simd_length(r.topRight - r.topLeft)
                    let h = simd_length(r.bottomLeft - r.topLeft)
                    rectObsMatches.append((obs, r, w * h))
                }
            }
        }

        // Foreground instance segmentation (captures circles, ovals, organic shapes, frames)
        let fgMatch = detectForegroundInstanceBox(handler: handler, portraitTapTopLeft: portraitTapTopLeft)

        if let fg = fgMatch {
            let fgNonRect = fg.fillRatio < 0.84
            if rectObsMatches.isEmpty || fgNonRect {
                return TapSegmentResult(
                    visionRect: fg.rect,
                    rectObservation: nil,
                    isNonRectangular: fgNonRect,
                    usedInnerFrame: false
                )
            }
        }

        if !rectObsMatches.isEmpty {
            let sortedByArea = rectObsMatches.sorted { $0.area < $1.area }
            let chosen: (obs: VNRectangleObservation, rect: VisionRectInput, area: Float)
            var usedInner = false

            if sortedByArea.count >= 2 {
                let smallest = sortedByArea[0]
                let largest = sortedByArea[sortedByArea.count - 1]
                let ratio = smallest.area / max(1e-5, largest.area)
                if ratio >= 0.42 && ratio <= 0.94 {
                    chosen = (dimensionBasis == .insideFrame) ? smallest : largest
                    usedInner = (dimensionBasis == .insideFrame)
                } else {
                    chosen = sortedByArea[sortedByArea.count - 1]
                }
            } else {
                chosen = sortedByArea[0]
            }

            return TapSegmentResult(
                visionRect: chosen.rect,
                rectObservation: chosen.obs,
                isNonRectangular: false,
                usedInnerFrame: usedInner
            )
        }

        // Wall-contrast region-grow fallback for flat or low-relief art of any shape
        if let contrastBox = detectWallContrastRegion(pixelBuffer: pixelBuffer, portraitTapTopLeft: portraitTapTopLeft) {
            return TapSegmentResult(
                visionRect: contrastBox.rect,
                rectObservation: nil,
                isNonRectangular: contrastBox.isNonRect,
                usedInnerFrame: false
            )
        }

        return nil
    }

    static func cropArtwork(
        from pixelBuffer: CVPixelBuffer,
        segment: TapSegmentResult,
        ciContext: CIContext
    ) -> UIImage? {
        let baseCI = CIImage(cvPixelBuffer: pixelBuffer).oriented(.right)
        let extent = baseCI.extent
        guard extent.width > 64, extent.height > 64 else { return nil }

        if let obs = segment.rectObservation, let filter = CIFilter(name: "CIPerspectiveCorrection") {
            let cx = (obs.topLeft.x + obs.topRight.x + obs.bottomRight.x + obs.bottomLeft.x) * 0.25
            let cy = (obs.topLeft.y + obs.topRight.y + obs.bottomRight.y + obs.bottomLeft.y) * 0.25
            func toCI(_ pt: CGPoint) -> CIVector {
                let tx = cx + (pt.x - cx) * 0.992
                let ty = cy + (pt.y - cy) * 0.992
                let px = max(extent.minX, min(extent.maxX, extent.origin.x + tx * extent.width))
                let py = max(extent.minY, min(extent.maxY, extent.origin.y + ty * extent.height))
                return CIVector(x: px, y: py)
            }
            filter.setValue(baseCI, forKey: kCIInputImageKey)
            filter.setValue(toCI(obs.topLeft), forKey: "inputTopLeft")
            filter.setValue(toCI(obs.topRight), forKey: "inputTopRight")
            filter.setValue(toCI(obs.bottomRight), forKey: "inputBottomRight")
            filter.setValue(toCI(obs.bottomLeft), forKey: "inputBottomLeft")
            if let out = filter.outputImage {
                let outRect = out.extent.intersection(CGRect(origin: out.extent.origin, size: CGSize(width: 4096, height: 4096)))
                if outRect.width >= 48, outRect.height >= 48,
                   let cg = ciContext.createCGImage(out, from: outRect) {
                    return UIImage(cgImage: cg, scale: 1.0, orientation: .up)
                }
            }
        }

        // Tight crop for irregular/circular/unframed artwork
        let r = segment.visionRect
        let minX = min(r.topLeft.x, r.bottomLeft.x)
        let maxX = max(r.topRight.x, r.bottomRight.x)
        let minYTop = min(r.topLeft.y, r.topRight.y)
        let maxYTop = max(r.bottomLeft.y, r.bottomRight.y)
        let pad: Float = 0.01
        let x0 = extent.origin.x + CGFloat(max(0, minX - pad)) * extent.width
        let x1 = extent.origin.x + CGFloat(min(1, maxX + pad)) * extent.width
        let y0 = extent.origin.y + CGFloat(max(0, 1.0 - maxYTop - pad)) * extent.height
        let y1 = extent.origin.y + CGFloat(min(1, 1.0 - minYTop + pad)) * extent.height
        let cropRect = CGRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(1, y1 - y0)).intersection(extent)
        guard cropRect.width >= 48, cropRect.height >= 48,
              let cg = ciContext.createCGImage(baseCI, from: cropRect) else {
            return nil
        }
        return UIImage(cgImage: cg, scale: 1.0, orientation: .up)
    }

    // MARK: - Private Segmentation Helpers

    private static func detectForegroundInstanceBox(
        handler: VNImageRequestHandler,
        portraitTapTopLeft: SIMD2<Float>
    ) -> (rect: VisionRectInput, fillRatio: Float)? {
        let req = VNGenerateForegroundInstanceMaskRequest()
        guard (try? handler.perform([req])) != nil, let obs = req.results?.first else { return nil }

        let maskBuf = obs.instanceMask
        CVPixelBufferLockBaseAddress(maskBuf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(maskBuf, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(maskBuf) else { return nil }
        let w = CVPixelBufferGetWidth(maskBuf)
        let h = CVPixelBufferGetHeight(maskBuf)
        let stride = CVPixelBufferGetBytesPerRow(maskBuf)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        guard w > 8, h > 8 else { return nil }

        let tapX = min(w - 1, max(0, Int(portraitTapTopLeft.x * Float(w))))
        let tapY = min(h - 1, max(0, Int((1.0 - portraitTapTopLeft.y) * Float(h))))

        var hitID: UInt8 = 0
        outer: for dy in -2...2 {
            let y = min(h - 1, max(0, tapY + dy))
            for dx in -2...2 {
                let x = min(w - 1, max(0, tapX + dx))
                let val = ptr[y * stride + x]
                if val != 0 {
                    hitID = val
                    break outer
                }
            }
        }
        guard hitID != 0 else { return nil }

        var minX = w, maxX = -1, minY = h, maxY = -1
        var count = 0
        for y in 0..<h {
            let row = ptr.advanced(by: y * stride)
            for x in 0..<w where row[x] == hitID {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
                count += 1
            }
        }
        guard maxX > minX + 3, maxY > minY + 3, count > 20 else { return nil }

        let boxW = maxX - minX + 1
        let boxH = maxY - minY + 1
        let fillRatio = Float(count) / Float(boxW * boxH)

        // Convert Vision bottom-left mask coordinates to top-left normalized [0, 1]
        let nxL = Float(minX) / Float(w)
        let nxR = Float(maxX + 1) / Float(w)
        let nyT = 1.0 - Float(maxY + 1) / Float(h)
        let nyB = 1.0 - Float(minY) / Float(h)
        guard (nxR - nxL) >= 0.04, (nyB - nyT) >= 0.04 else { return nil }

        let vr = VisionRectInput(
            topLeft: SIMD2<Float>(nxL, nyT),
            topRight: SIMD2<Float>(nxR, nyT),
            bottomRight: SIMD2<Float>(nxR, nyB),
            bottomLeft: SIMD2<Float>(nxL, nyB),
            confidence: 0.90
        )
        return (vr, fillRatio)
    }

    private static func detectWallContrastRegion(
        pixelBuffer: CVPixelBuffer,
        portraitTapTopLeft: SIMD2<Float>
    ) -> (rect: VisionRectInput, isNonRect: Bool)? {
        // Sample rotated YCbCr/luma directly from the pixel buffer (BGRA or 420f/v luma)
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isBiPlanar = (format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                          format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        guard isBiPlanar else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
        let srcW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let srcH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let yPtr = yBase.assumingMemoryBound(to: UInt8.self)

        let gw = 96
        let gh = 128
        var luma = [Float](repeating: 0, count: gw * gh)
        for gy in 0..<gh {
            let sx = min(srcW - 1, max(0, Int((Float(gy) + 0.5) / Float(gh) * Float(srcW))))
            for gx in 0..<gw {
                let sy = min(srcH - 1, max(0, Int((1.0 - (Float(gx) + 0.5) / Float(gw)) * Float(srcH))))
                luma[gy * gw + gx] = Float(yPtr[sy * yStride + sx]) / 255.0
            }
        }

        let tx = min(gw - 2, max(1, Int(portraitTapTopLeft.x * Float(gw))))
        let ty = min(gh - 2, max(1, Int(portraitTapTopLeft.y * Float(gh))))

        // Estimate background wall luma around the perimeter of a ±30% window
        let winRx = max(14, Int(0.28 * Float(gw)))
        let winRy = max(18, Int(0.28 * Float(gh)))
        let x0 = max(0, tx - winRx)
        let x1 = min(gw - 1, tx + winRx)
        let y0 = max(0, ty - winRy)
        let y1 = min(gh - 1, ty + winRy)

        var borderSamples: [Float] = []
        for x in x0...x1 {
            borderSamples.append(luma[y0 * gw + x])
            borderSamples.append(luma[y1 * gw + x])
        }
        for y in y0...y1 {
            borderSamples.append(luma[y * gw + x0])
            borderSamples.append(luma[y * gw + x1])
        }
        borderSamples.sort()
        let wallLuma = borderSamples[borderSamples.count / 2]
        let tapLuma = luma[ty * gw + tx]
        guard abs(tapLuma - wallLuma) >= 0.08 else { return nil }

        // Flood fill connected pixels differing from the wall around the tap
        var visited = [Bool](repeating: false, count: gw * gh)
        var queue = [(tx, ty)]
        visited[ty * gw + tx] = true
        var qHead = 0
        var minGX = tx, maxGX = tx, minGY = ty, maxGY = ty
        var count = 0
        let thresh: Float = 0.075

        while qHead < queue.count && count < 4500 {
            let (cx, cy) = queue[qHead]
            qHead += 1
            count += 1
            if cx < minGX { minGX = cx }
            if cx > maxGX { maxGX = cx }
            if cy < minGY { minGY = cy }
            if cy > maxGY { maxGY = cy }

            let nbrs = [(cx - 1, cy), (cx + 1, cy), (cx, cy - 1), (cx, cy + 1)]
            for (nx, ny) in nbrs where nx >= x0 && nx <= x1 && ny >= y0 && ny <= y1 {
                let idx = ny * gw + nx
                if !visited[idx] && abs(luma[idx] - wallLuma) >= thresh {
                    visited[idx] = true
                    queue.append((nx, ny))
                }
            }
        }

        let bw = maxGX - minGX + 1
        let bh = maxGY - minGY + 1
        guard bw >= 5, bh >= 6, bw < Int(Float(winRx) * 1.9), bh < Int(Float(winRy) * 1.9) else { return nil }

        let fillRatio = Float(count) / Float(bw * bh)
        let nxL = Float(minGX) / Float(gw)
        let nxR = Float(maxGX + 1) / Float(gw)
        let nyT = Float(minGY) / Float(gh)
        let nyB = Float(maxGY + 1) / Float(gh)
        let vr = VisionRectInput(
            topLeft: SIMD2<Float>(nxL, nyT),
            topRight: SIMD2<Float>(nxR, nyT),
            bottomRight: SIMD2<Float>(nxR, nyB),
            bottomLeft: SIMD2<Float>(nxL, nyB),
            confidence: 0.78
        )
        return (vr, fillRatio < 0.84)
    }
}
