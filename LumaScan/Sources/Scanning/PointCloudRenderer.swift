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

    private let renderLock = NSLock()
    private var latestFrame: ARFrame?
    private var pointVertices: [(SIMD4<Float>, SIMD4<Float>)] = []
    private var meshVertices: [(SIMD4<Float>, SIMD4<Float>)] = []
    private var cameraTrail: [SIMD3<Float>] = []
    private var overlayMode: LiveOverlayMode = .coverageOverlay
    private var haloCenter: SIMD3<Float>? = nil
    private var haloRadius: Float = 0
    private var isHealMode: Bool = false
    private var viewportSize: CGSize = CGSize(width: 1170, height: 2532)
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
        buildPipelines(mtkView: mtkView)
    }

    func update(
        frame: ARFrame?,
        overlayMode: LiveOverlayMode,
        pointVertices: [(SIMD4<Float>, SIMD4<Float>)]? = nil,
        meshVertices: [(SIMD4<Float>, SIMD4<Float>)]? = nil,
        cameraTrail: [SIMD3<Float>]? = nil,
        haloCenter: SIMD3<Float>? = nil,
        haloRadius: Float = 0,
        isHealMode: Bool = false
    ) {
        renderLock.lock()
        if let frame { self.latestFrame = frame }
        self.overlayMode = overlayMode
        if let pointVertices { self.pointVertices = pointVertices }
        if let meshVertices { self.meshVertices = meshVertices }
        if let cameraTrail { self.cameraTrail = cameraTrail }
        self.haloCenter = haloCenter
        self.haloRadius = haloRadius
        self.isHealMode = isHealMode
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
        let frame = latestFrame
        let mode = overlayMode
        let pts = pointVertices
        let mesh = meshVertices
        let trail = cameraTrail
        let hCenter = haloCenter
        let hRadius = haloRadius
        let heal = isHealMode
        let vpSize = view.bounds.size.width > 0 ? view.bounds.size : viewportSize
        renderLock.unlock()

        if let frame {
            drawCameraBackground(frame: frame, viewportSize: vpSize, encoder: encoder)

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
            let elapsed = Float(CFAbsoluteTimeGetCurrent() - startTime)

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
            case .coverageOverlay:
                if !mesh.isEmpty {
                    drawMeshOverlay(vertices: mesh, uniforms: &sceneUniforms, encoder: encoder)
                }
                if !pts.isEmpty {
                    drawPoints(vertices: Array(pts.prefix(25_000)), uniforms: &sceneUniforms, encoder: encoder)
                }
            case .pointCloud:
                if !pts.isEmpty {
                    drawPoints(vertices: pts, uniforms: &sceneUniforms, encoder: encoder)
                }
            case .minimal:
                break
            }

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

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    // MARK: - Render Passes

    private func drawCameraBackground(
        frame: ARFrame,
        viewportSize: CGSize,
        encoder: MTLRenderCommandEncoder
    ) {
        guard let cameraPipeline, let textureCache else { return }
        let pixelBuffer = frame.capturedImage
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else { return }

        guard let texY = makeTexture(from: pixelBuffer, pixelFormat: .r8Unorm, planeIndex: 0, cache: textureCache),
              let texCbCr = makeTexture(from: pixelBuffer, pixelFormat: .rg8Unorm, planeIndex: 1, cache: textureCache) else {
            return
        }

        let displayTransform = frame.displayTransform(for: .portrait, viewportSize: viewportSize)
        let inv = displayTransform.inverted()
        var uniforms = CameraUniforms(
            uvRow0: SIMD4<Float>(Float(inv.a), Float(inv.c), Float(inv.tx), 0),
            uvRow1: SIMD4<Float>(Float(inv.b), Float(inv.d), Float(inv.ty), 0)
        )

        encoder.setRenderPipelineState(cameraPipeline)
        if let ds = depthStencilDisabled { encoder.setDepthStencilState(ds) }
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CameraUniforms>.stride, index: 0)
        encoder.setFragmentTexture(CVMetalTextureGetTexture(texY), index: 0)
        encoder.setFragmentTexture(CVMetalTextureGetTexture(texCbCr), index: 1)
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
                let alpha = 0.15 + 0.65 * (Float(idx) / count)
                lineVerts.append((
                    SIMD4<Float>(pos.x, pos.y, pos.z, alpha),
                    SIMD4<Float>(0.20, 0.85, 0.98, 1.0)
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
            let pulseRadius = haloRadius * (1.0 + 0.04 * sin(elapsed * 3.5))
            let ringColor = isHealMode
                ? SIMD4<Float>(0.18, 0.95, 0.65, 1.0)
                : SIMD4<Float>(0.22, 0.85, 1.0, 1.0)

            var ringVerts: [(SIMD4<Float>, SIMD4<Float>)] = []
            ringVerts.reserveCapacity((segments + 1) * 2)

            // Horizontal equatorial ring
            for i in 0...segments {
                let angle = Float(i) / Float(segments) * (.pi * 2)
                let p = center + SIMD3<Float>(cos(angle) * pulseRadius, 0, sin(angle) * pulseRadius)
                ringVerts.append((SIMD4<Float>(p.x, p.y, p.z, 0.90), ringColor))
            }
            let bytes = ringVerts.count * MemoryLayout<(SIMD4<Float>, SIMD4<Float>)>.stride
            if let buf = device.makeBuffer(bytes: ringVerts, length: bytes, options: .storageModeShared) {
                encoder.setVertexBuffer(buf, offset: 0, index: 0)
                encoder.drawPrimitives(type: .lineStrip, vertexStart: 0, vertexCount: ringVerts.count)
            }

            if isHealMode {
                // Vertical meridian ring to clearly depict the 3D Heal sphere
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
            nil,
            cache,
            pixelBuffer,
            nil,
            pixelFormat,
            width,
            height,
            planeIndex,
            &texture
        )
        return status == kCVReturnSuccess ? texture : nil
    }

    private func buildPipelines(mtkView: MTKView) {
        guard let library = device.makeDefaultLibrary() else { return }

        let camDesc = MTLRenderPipelineDescriptor()
        camDesc.vertexFunction = library.makeFunction(name: "cameraBackgroundVertex")
        camDesc.fragmentFunction = library.makeFunction(name: "cameraBackgroundFragment")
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
}

private struct SceneUniforms {
    var viewProjection: simd_float4x4
    var cameraPosAndTime: SIMD4<Float>
    var haloCenterAndRadius: SIMD4<Float>
    var haloColorAndMode: SIMD4<Float>
}
