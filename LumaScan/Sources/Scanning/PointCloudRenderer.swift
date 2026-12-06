import ARKit
import CoreVideo
import Foundation
import Metal
import MetalKit
import simd

final class PointCloudRenderer: NSObject, MTKViewDelegate {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var textureCache: CVMetalTextureCache?

    private var cameraPipeline: MTLRenderPipelineState?
    private var pointPipeline: MTLRenderPipelineState?
    private var meshOverlayPipeline: MTLRenderPipelineState?
    private var linePipeline: MTLRenderPipelineState?

    private var depthStencilDisabled: MTLDepthStencilState?
    private var depthStencilReadWrite: MTLDepthStencilState?

    // Pre-allocated fallback 1x1 black/empty textures so shader bindings are always valid
    private var fallbackBlackTex: MTLTexture?
    private var fallbackZeroCoverageTex: MTLTexture?
    private var fallbackZeroDepthTex: MTLTexture?
    private var coverageMaskTex: MTLTexture?
    private var coverageTexSize = (width: 0, height: 0)

    private let renderLock = NSLock()
    private var latestFrame: ARFrame?
    private var latestNightDepthBuffer: CVPixelBuffer?
    private var isNightStandaloneMode = false
    private var cameraFeedHidden = false
    private var nightPalette: NightPalette = .phosphor

    private var pointVertices: [(SIMD4<Float>, SIMD4<Float>)] = []
    private var meshVertices: [(SIMD4<Float>, SIMD4<Float>)] = []
    private var cameraTrail: [SIMD3<Float>] = []
    private var overlayMode: LiveOverlayMode = .unscannedMask
    private var haloCenter: SIMD3<Float>? = nil
    private var haloRadius: Float = 0
    private var isHealMode: Bool = false
    private var viewportSize: CGSize = CGSize(width: 390, height: 844)
    private let startTime = CFAbsoluteTimeGetCurrent()

    init?(mtkView: MTKView) {
        guard let device = mtkView.device ?? MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            return nil
        }
        self.device = device
        self.commandQueue = queue
        super.init()

        mtkView.device = device
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.depthStencilPixelFormat = .depth32Float
        mtkView.framebufferOnly = true
        mtkView.delegate = self

        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        buildFallbackTextures()
        buildPipelines(mtkView: mtkView)
    }

    func update(
        frame: ARFrame?,
        overlayMode: LiveOverlayMode,
        cameraFeedHidden: Bool = false,
        nightPalette: NightPalette = .phosphor,
        coverageMaskBytes: [UInt8]? = nil,
        coverageMaskSize: (Int, Int)? = nil,
        pointVertices: [(SIMD4<Float>, SIMD4<Float>)]? = nil,
        meshVertices: [(SIMD4<Float>, SIMD4<Float>)]? = nil,
        cameraTrail: [SIMD3<Float>]? = nil,
        haloCenter: SIMD3<Float>? = nil,
        haloRadius: Float = 0,
        isHealMode: Bool = false
    ) {
        renderLock.lock()
        isNightStandaloneMode = false
        if let frame { self.latestFrame = frame }
        self.overlayMode = overlayMode
        self.cameraFeedHidden = cameraFeedHidden
        self.nightPalette = nightPalette
        if let bytes = coverageMaskBytes, let size = coverageMaskSize {
            uploadCoverageMaskLocked(bytes: bytes, width: size.0, height: size.1)
        }
        if let pointVertices { self.pointVertices = pointVertices }
        if let meshVertices { self.meshVertices = meshVertices }
        if let cameraTrail { self.cameraTrail = cameraTrail }
        self.haloCenter = haloCenter
        self.haloRadius = haloRadius
        self.isHealMode = isHealMode
        renderLock.unlock()
    }

    func updateNightDepthFrame(_ depthBuffer: CVPixelBuffer, palette: NightPalette? = nil) {
        renderLock.lock()
        isNightStandaloneMode = true
        latestNightDepthBuffer = depthBuffer
        if let palette { self.nightPalette = palette }
        renderLock.unlock()
    }

    func setNightAppearance(cameraHidden: Bool, palette: NightPalette) {
        renderLock.lock()
        self.cameraFeedHidden = cameraHidden
        self.nightPalette = palette
        renderLock.unlock()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        renderLock.lock()
        viewportSize = size
        renderLock.unlock()
    }

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let descriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            return
        }

        renderLock.lock()
        let standaloneNight = isNightStandaloneMode
        let nightDepth = latestNightDepthBuffer
        let frame = latestFrame
        let mode = overlayMode
        let camOff = cameraFeedHidden
        let palette = nightPalette
        let covTex = coverageMaskTex ?? fallbackZeroCoverageTex
        let pts = pointVertices
        let mesh = meshVertices
        let trail = cameraTrail
        let hCenter = haloCenter
        let hRadius = haloRadius
        let heal = isHealMode
        let vpSize = view.bounds.size.width > 0 ? view.bounds.size : viewportSize
        renderLock.unlock()

        let elapsed = Float(CFAbsoluteTimeGetCurrent() - startTime)

        if standaloneNight, let nightDepth {
            drawStandaloneNightVision(
                depthBuffer: nightDepth,
                viewportSize: vpSize,
                palette: palette,
                elapsed: elapsed,
                encoder: encoder
            )
        } else if let frame {
            drawARComposite(
                frame: frame,
                viewportSize: vpSize,
                overlayMode: mode,
                cameraOff: camOff,
                palette: palette,
                coverageTex: covTex,
                elapsed: elapsed,
                encoder: encoder
            )

            let viewMatrix = frame.camera.viewMatrix(for: .portrait)
            let projMatrix = frame.camera.projectionMatrix(
                for: .portrait,
                viewportSize: vpSize,
                zNear: 0.05,
                zFar: 40.0
            )
            let viewProj = projMatrix * viewMatrix
            let camPos = SIMD3<Float>(
                frame.camera.transform.columns.3.x,
                frame.camera.transform.columns.3.y,
                frame.camera.transform.columns.3.z
            )

            var sceneUniforms = SceneUniforms(
                viewProjection: viewProj,
                cameraPosAndTime: SIMD4<Float>(camPos.x, camPos.y, camPos.z, elapsed),
                haloCenterAndRadius: SIMD4<Float>(
                    hCenter?.x ?? 0,
                    hCenter?.y ?? 0,
                    hCenter?.z ?? 0,
                    hCenter != nil ? hRadius : 0
                ),
                haloColorAndMode: SIMD4<Float>(
                    heal ? 0.13 : 0.22,
                    heal ? 0.90 : 0.82,
                    heal ? 0.62 : 0.96,
                    heal ? 1.0 : 0.0
                )
            )

            switch mode {
            case .unscannedMask:
                if !pts.isEmpty && !camOff {
                    drawPoints(vertices: Array(pts.prefix(12_000)), uniforms: &sceneUniforms, encoder: encoder)
                }
            case .wireframe:
                if !mesh.isEmpty {
                    drawMeshOverlay(vertices: mesh, uniforms: &sceneUniforms, encoder: encoder)
                }
                if !pts.isEmpty {
                    drawPoints(vertices: Array(pts.prefix(20_000)), uniforms: &sceneUniforms, encoder: encoder)
                }
            case .clean:
                break
            }

            if !camOff {
                drawTrailAndHalo(
                    trail: trail,
                    haloCenter: hCenter,
                    haloRadius: hRadius,
                    isHealMode: heal,
                    elapsed: elapsed,
                    uniforms: &sceneUniforms,
                    encoder: encoder
                )
            }
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    // MARK: - Render Passes

    private func drawARComposite(
        frame: ARFrame,
        viewportSize: CGSize,
        overlayMode: LiveOverlayMode,
        cameraOff: Bool,
        palette: NightPalette,
        coverageTex: MTLTexture?,
        elapsed: Float,
        encoder: MTLRenderCommandEncoder
    ) {
        guard let cameraPipeline, let textureCache else { return }
        let pixelBuffer = frame.capturedImage
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else { return }

        guard let texY = makeTexture(from: pixelBuffer, pixelFormat: .r8Unorm, planeIndex: 0, cache: textureCache),
              let texCbCr = makeTexture(from: pixelBuffer, pixelFormat: .rg8Unorm, planeIndex: 1, cache: textureCache) else {
            return
        }

        var depthMTL: MTLTexture? = fallbackZeroDepthTex
        if let depthBuf = (frame.smoothedSceneDepth ?? frame.sceneDepth)?.depthMap,
           let dTex = makeSinglePlaneTexture(from: depthBuf, pixelFormat: .r32Float, cache: textureCache) {
            depthMTL = CVMetalTextureGetTexture(dTex)
        }

        let displayTransform = frame.displayTransform(for: .portrait, viewportSize: viewportSize)
        let inv = displayTransform.inverted()
        var uniforms = CameraUniforms(
            uvRow0: SIMD4<Float>(Float(inv.a), Float(inv.c), Float(inv.tx), 0),
            uvRow1: SIMD4<Float>(Float(inv.b), Float(inv.d), Float(inv.ty), 0),
            modeFlags: SIMD4<Float>(
                overlayMode.shaderIndex,
                cameraOff ? 1.0 : 0.0,
                palette.shaderIndex,
                elapsed
            )
        )

        encoder.setRenderPipelineState(cameraPipeline)
        if let ds = depthStencilDisabled { encoder.setDepthStencilState(ds) }
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CameraUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<CameraUniforms>.stride, index: 0)
        encoder.setFragmentTexture(CVMetalTextureGetTexture(texY), index: 0)
        encoder.setFragmentTexture(CVMetalTextureGetTexture(texCbCr), index: 1)
        encoder.setFragmentTexture(coverageTex ?? fallbackZeroCoverageTex, index: 2)
        encoder.setFragmentTexture(depthMTL, index: 3)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func drawStandaloneNightVision(
        depthBuffer: CVPixelBuffer,
        viewportSize: CGSize,
        palette: NightPalette,
        elapsed: Float,
        encoder: MTLRenderCommandEncoder
    ) {
        guard let cameraPipeline, let textureCache,
              let depthCV = makeSinglePlaneTexture(from: depthBuffer, pixelFormat: .r32Float, cache: textureCache) else {
            return
        }

        // Aspect-fill portrait crop for landscape-right 4:3 LiDAR depth buffer:
        // sensorU = viewUV.y, sensorV = 1.0 - viewUV.x (with centered aspect crop)
        let bufW = Float(max(1, CVPixelBufferGetWidth(depthBuffer)))
        let bufH = Float(max(1, CVPixelBufferGetHeight(depthBuffer)))
        let portraitSensorAspect = bufH / bufW // e.g., 240/320 = 0.75
        let viewAspect = Float(max(0.1, viewportSize.width / max(1.0, viewportSize.height)))

        var scaleU: Float = 1.0
        var scaleV: Float = 1.0
        if viewAspect < portraitSensorAspect {
            // Portrait phone screen is narrower than 3:4 -> crop left/right (which is sensorV)
            scaleV = viewAspect / portraitSensorAspect
        } else {
            scaleU = portraitSensorAspect / viewAspect
        }
        let offU = (1.0 - scaleU) * 0.5
        let offV = (1.0 - scaleV) * 0.5

        // mappedU = scaleU * viewUV.y + offU
        // mappedV = -scaleV * viewUV.x + (scaleV + offV)
        var uniforms = CameraUniforms(
            uvRow0: SIMD4<Float>(0, scaleU, offU, 0),
            uvRow1: SIMD4<Float>(-scaleV, 0, scaleV + offV, 0),
            modeFlags: SIMD4<Float>(2.0, 1.0, palette.shaderIndex, elapsed)
        )

        encoder.setRenderPipelineState(cameraPipeline)
        if let ds = depthStencilDisabled { encoder.setDepthStencilState(ds) }
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CameraUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<CameraUniforms>.stride, index: 0)
        encoder.setFragmentTexture(fallbackBlackTex, index: 0)
        encoder.setFragmentTexture(fallbackBlackTex, index: 1)
        encoder.setFragmentTexture(fallbackZeroCoverageTex, index: 2)
        encoder.setFragmentTexture(CVMetalTextureGetTexture(depthCV), index: 3)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private func drawPoints(
        vertices: [(SIMD4<Float>, SIMD4<Float>)],
        uniforms: inout SceneUniforms,
        encoder: MTLRenderCommandEncoder
    ) {
        guard let pointPipeline, !vertices.isEmpty else { return }
        let byteSize = vertices.count * MemoryLayout<(SIMD4<Float>, SIMD4<Float>)>.stride
        guard let buffer = device.makeBuffer(bytes: vertices, length: byteSize, options: .storageModeShared) else {
            return
        }
        encoder.setRenderPipelineState(pointPipeline)
        if let ds = depthStencilReadWrite { encoder.setDepthStencilState(ds) }
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<SceneUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: vertices.count)
    }

    private func drawMeshOverlay(
        vertices: [(SIMD4<Float>, SIMD4<Float>)],
        uniforms: inout SceneUniforms,
        encoder: MTLRenderCommandEncoder
    ) {
        guard let meshOverlayPipeline, !vertices.isEmpty else { return }
        let byteSize = vertices.count * MemoryLayout<(SIMD4<Float>, SIMD4<Float>)>.stride
        guard let buffer = device.makeBuffer(bytes: vertices, length: byteSize, options: .storageModeShared) else {
            return
        }
        encoder.setRenderPipelineState(meshOverlayPipeline)
        if let ds = depthStencilReadWrite { encoder.setDepthStencilState(ds) }
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<SceneUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SceneUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
    }

    private func drawTrailAndHalo(
        trail: [SIMD3<Float>],
        haloCenter: SIMD3<Float>?,
        haloRadius: Float,
        isHealMode: Bool,
        elapsed: Float,
        uniforms: inout SceneUniforms,
        encoder: MTLRenderCommandEncoder
    ) {
        guard let linePipeline else { return }
        encoder.setRenderPipelineState(linePipeline)
        if let ds = depthStencilReadWrite { encoder.setDepthStencilState(ds) }
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<SceneUniforms>.stride, index: 1)

        if trail.count >= 2 {
            var lineVerts: [(SIMD4<Float>, SIMD4<Float>)] = []
            lineVerts.reserveCapacity(trail.count)
            let count = Float(trail.count)
            for (idx, pos) in trail.enumerated() {
                let alpha = 0.15 + 0.55 * (Float(idx) / count)
                lineVerts.append((
                    SIMD4<Float>(pos.x, pos.y, pos.z, alpha),
                    SIMD4<Float>(0.95, 0.72, 0.22, 1.0)
                ))
            }
            let bytes = lineVerts.count * MemoryLayout<(SIMD4<Float>, SIMD4<Float>)>.stride
            if let buf = device.makeBuffer(bytes: lineVerts, length: bytes, options: .storageModeShared) {
                encoder.setVertexBuffer(buf, offset: 0, index: 0)
                encoder.drawPrimitives(type: .lineStrip, vertexStart: 0, vertexCount: lineVerts.count)
            }
        }

        if let center = haloCenter, haloRadius > 0.01 {
            let segments = 48
            let pulseRadius = haloRadius * (1.0 + 0.035 * sin(elapsed * 3.5))
            let ringColor = isHealMode
                ? SIMD4<Float>(0.18, 0.95, 0.65, 1.0)
                : SIMD4<Float>(0.98, 0.76, 0.24, 0.90)

            var ringVerts: [(SIMD4<Float>, SIMD4<Float>)] = []
            ringVerts.reserveCapacity(segments + 1)
            for i in 0...segments {
                let angle = Float(i) / Float(segments) * (.pi * 2)
                let p = center + SIMD3<Float>(cos(angle) * pulseRadius, 0, sin(angle) * pulseRadius)
                ringVerts.append((SIMD4<Float>(p.x, p.y, p.z, 0.85), ringColor))
            }
            let bytes = ringVerts.count * MemoryLayout<(SIMD4<Float>, SIMD4<Float>)>.stride
            if let buf = device.makeBuffer(bytes: ringVerts, length: bytes, options: .storageModeShared) {
                encoder.setVertexBuffer(buf, offset: 0, index: 0)
                encoder.drawPrimitives(type: .lineStrip, vertexStart: 0, vertexCount: ringVerts.count)
            }

            if isHealMode {
                var vRing: [(SIMD4<Float>, SIMD4<Float>)] = []
                for i in 0...segments {
                    let angle = Float(i) / Float(segments) * (.pi * 2)
                    let p = center + SIMD3<Float>(cos(angle) * pulseRadius, sin(angle) * pulseRadius, 0)
                    vRing.append((SIMD4<Float>(p.x, p.y, p.z, 0.72), ringColor))
                }
                let vBytes = vRing.count * MemoryLayout<(SIMD4<Float>, SIMD4<Float>)>.stride
                if let buf = device.makeBuffer(bytes: vRing, length: vBytes, options: .storageModeShared) {
                    encoder.setVertexBuffer(buf, offset: 0, index: 0)
                    encoder.drawPrimitives(type: .lineStrip, vertexStart: 0, vertexCount: vRing.count)
                }
            }
        }
    }

    // MARK: - Helpers

    private func uploadCoverageMaskLocked(bytes: [UInt8], width: Int, height: Int) {
        guard width > 0, height > 0, bytes.count == width * height else { return }
        if coverageMaskTex == nil || coverageTexSize.width != width || coverageTexSize.height != height {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r8Unorm,
                width: width,
                height: height,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            coverageMaskTex = device.makeTexture(descriptor: desc)
            coverageTexSize = (width, height)
        }
        coverageMaskTex?.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: bytes,
            bytesPerRow: width
        )
    }

    private func buildFallbackTextures() {
        let zeroDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false)
        zeroDesc.usage = [.shaderRead]
        var zeroByte: UInt8 = 0
        fallbackZeroCoverageTex = device.makeTexture(descriptor: zeroDesc)
        fallbackZeroCoverageTex?.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zeroByte, bytesPerRow: 1)

        fallbackBlackTex = device.makeTexture(descriptor: zeroDesc)
        fallbackBlackTex?.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zeroByte, bytesPerRow: 1)

        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: 1, height: 1, mipmapped: false)
        depthDesc.usage = [.shaderRead]
        var zeroFloat: Float = 0
        fallbackZeroDepthTex = device.makeTexture(descriptor: depthDesc)
        fallbackZeroDepthTex?.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zeroFloat, bytesPerRow: 4)
    }

    private func makeTexture(
        from pixelBuffer: CVPixelBuffer,
        pixelFormat: MTLPixelFormat,
        planeIndex: Int,
        cache: CVMetalTextureCache
    ) -> CVMetalTexture? {
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, planeIndex)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, planeIndex)
        var texture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, pixelBuffer, nil, pixelFormat, width, height, planeIndex, &texture
        )
        return status == kCVReturnSuccess ? texture : nil
    }

    private func makeSinglePlaneTexture(
        from pixelBuffer: CVPixelBuffer,
        pixelFormat: MTLPixelFormat,
        cache: CVMetalTextureCache
    ) -> CVMetalTexture? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        var texture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, pixelBuffer, nil, pixelFormat, width, height, 0, &texture
        )
        return status == kCVReturnSuccess ? texture : nil
    }

    private func buildPipelines(mtkView: MTKView) {
        guard let library = device.makeDefaultLibrary() else { return }

        let camDesc = MTLRenderPipelineDescriptor()
        camDesc.vertexFunction = library.makeFunction(name: "cameraBackgroundVertex")
        camDesc.fragmentFunction = library.makeFunction(name: "scannerCompositeFragment")
        camDesc.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat
        camDesc.depthAttachmentPixelFormat = mtkView.depthStencilPixelFormat
        cameraPipeline = try? device.makeRenderPipelineState(descriptor: camDesc)

        let ptDesc = MTLRenderPipelineDescriptor()
        ptDesc.vertexFunction = library.makeFunction(name: "pointCloudVertex")
        ptDesc.fragmentFunction = library.makeFunction(name: "pointCloudFragment")
        ptDesc.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat
        ptDesc.depthAttachmentPixelFormat = mtkView.depthStencilPixelFormat
        enableAlphaBlending(ptDesc.colorAttachments[0])
        pointPipeline = try? device.makeRenderPipelineState(descriptor: ptDesc)

        let meshDesc = MTLRenderPipelineDescriptor()
        meshDesc.vertexFunction = library.makeFunction(name: "meshOverlayVertex")
        meshDesc.fragmentFunction = library.makeFunction(name: "meshOverlayFragment")
        meshDesc.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat
        meshDesc.depthAttachmentPixelFormat = mtkView.depthStencilPixelFormat
        enableAlphaBlending(meshDesc.colorAttachments[0])
        meshOverlayPipeline = try? device.makeRenderPipelineState(descriptor: meshDesc)

        let lineDesc = MTLRenderPipelineDescriptor()
        lineDesc.vertexFunction = library.makeFunction(name: "simpleLineVertex")
        lineDesc.fragmentFunction = library.makeFunction(name: "simpleLineFragment")
        lineDesc.colorAttachments[0].pixelFormat = mtkView.colorPixelFormat
        lineDesc.depthAttachmentPixelFormat = mtkView.depthStencilPixelFormat
        enableAlphaBlending(lineDesc.colorAttachments[0])
        linePipeline = try? device.makeRenderPipelineState(descriptor: lineDesc)

        let dsDisabled = MTLDepthStencilDescriptor()
        dsDisabled.depthCompareFunction = .always
        dsDisabled.isDepthWriteEnabled = false
        depthStencilDisabled = device.makeDepthStencilState(descriptor: dsDisabled)

        let dsRW = MTLDepthStencilDescriptor()
        dsRW.depthCompareFunction = .lessEqual
        dsRW.isDepthWriteEnabled = true
        depthStencilReadWrite = device.makeDepthStencilState(descriptor: dsRW)
    }

    private func enableAlphaBlending(_ attachment: MTLRenderPipelineColorAttachmentDescriptor) {
        attachment.isBlendingEnabled = true
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        attachment.sourceRGBBlendFactor = .sourceAlpha
        attachment.sourceAlphaBlendFactor = .sourceAlpha
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    }
}

private struct CameraUniforms {
    var uvRow0: SIMD4<Float>
    var uvRow1: SIMD4<Float>
    var modeFlags: SIMD4<Float>
}

private struct SceneUniforms {
    var viewProjection: simd_float4x4
    var cameraPosAndTime: SIMD4<Float>
    var haloCenterAndRadius: SIMD4<Float>
    var haloColorAndMode: SIMD4<Float>
}
