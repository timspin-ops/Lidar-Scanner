import SceneKit
import SwiftUI
import UIKit
import simd

enum ViewerNavigationMode: String, CaseIterable, Identifiable {
    case orbit = "Orbit"
    case fly = "Fly"

    var id: String { rawValue }
}

@MainActor
final class ViewerCameraController: ObservableObject {
    @Published var mode: ViewerNavigationMode = .orbit
    fileprivate var resetHandler: (@MainActor () -> Void)?
    fileprivate var moveHandler: (@MainActor (Float, Float, Float) -> Void)?

    func resetView() {
        resetHandler?()
    }

    func move(forward: Float = 0, right: Float = 0, up: Float = 0) {
        moveHandler?(forward, right, up)
    }
}

struct SceneKitModelView: UIViewRepresentable {
    let mesh: ScanMesh
    let pointCloud: PointCloudData
    let renderMode: ScanViewRenderMode
    var textureImage: UIImage? = nil
    var sourceUSDZURL: URL? = nil
    var healSphere: HealRegion? = nil
    var hotspotSuggestions: [HealRegion] = []
    var cameraController: ViewerCameraController? = nil
    var onTapSurface: ((SIMD3<Float>) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(onTapSurface: onTapSurface, cameraController: cameraController)
    }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero)
        view.allowsCameraControl = false
        view.autoenablesDefaultLighting = false
        view.antialiasingMode = .multisampling4X
        view.backgroundColor = UIColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1.0)

        let scene = SCNScene()
        view.scene = scene

        let camNode = SCNNode()
        camNode.name = "mainCamera"
        camNode.camera = SCNCamera()
        camNode.camera?.zNear = 0.01
        camNode.camera?.zFar = 120
        camNode.camera?.fieldOfView = 55
        scene.rootNode.addChildNode(camNode)
        view.pointOfView = camNode

        let keyLight = SCNNode()
        keyLight.light = SCNLight()
        keyLight.light?.type = .directional
        keyLight.light?.intensity = 1050
        keyLight.eulerAngles = SCNVector3(-Float.pi / 3, Float.pi / 4, 0)
        scene.rootNode.addChildNode(keyLight)

        let fillLight = SCNNode()
        fillLight.light = SCNLight()
        fillLight.light?.type = .directional
        fillLight.light?.intensity = 520
        fillLight.eulerAngles = SCNVector3(Float.pi / 4, -Float.pi * 0.75, 0)
        scene.rootNode.addChildNode(fillLight)

        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 580
        scene.rootNode.addChildNode(ambient)

        let coord = context.coordinator
        coord.scnView = view

        // 1-finger pan: Orbit around pivot (Orbit mode) or look around from eye (Fly mode)
        let oneFingerPan = UIPanGestureRecognizer(target: coord, action: #selector(Coordinator.handleOrbitOrLookPan(_:)))
        oneFingerPan.minimumNumberOfTouches = 1
        oneFingerPan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(oneFingerPan)

        // 2-finger pan: Free 3D truck/slide anywhere across scene
        let twoFingerPan = UIPanGestureRecognizer(target: coord, action: #selector(Coordinator.handleMovePan(_:)))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        view.addGestureRecognizer(twoFingerPan)

        // Pinch: Smooth zoom, seamlessly flying forward into interiors once close
        let pinch = UIPinchGestureRecognizer(target: coord, action: #selector(Coordinator.handlePinch(_:)))
        view.addGestureRecognizer(pinch)

        // Double-tap: Focus & center pivot onto any tapped 3D spot
        let doubleTap = UITapGestureRecognizer(target: coord, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)

        // Single-tap: Surface picker callback (Heal mode)
        let tap = UITapGestureRecognizer(target: coord, action: #selector(Coordinator.handleTap(_:)))
        tap.numberOfTapsRequired = 1
        if onTapSurface == nil {
            tap.require(toFail: doubleTap)
        }
        view.addGestureRecognizer(tap)

        return view
    }

    func updateUIView(_ uiView: SCNView, context: Context) {
        let coord = context.coordinator
        coord.onTapSurface = onTapSurface
        coord.attachController(cameraController)

        guard let scene = uiView.scene else { return }
        scene.rootNode.childNode(withName: "modelContainer", recursively: false)?.removeFromParentNode()

        let container = SCNNode()
        container.name = "modelContainer"

        var usedNativeUSDZ = false
        if renderMode == .textured,
           healSphere == nil,
           hotspotSuggestions.isEmpty,
           let usdzURL = sourceUSDZURL,
           let usdzScene = try? SCNScene(url: usdzURL, options: nil),
           !usdzScene.rootNode.childNodes.isEmpty {
            let holder = SCNNode()
            holder.name = "interactiveTarget"
            for child in usdzScene.rootNode.childNodes {
                holder.addChildNode(child)
            }
            let (bMin, bMax) = holder.boundingBox
            let minF = SIMD3<Float>(bMin.x, bMin.y, bMin.z)
            let maxF = SIMD3<Float>(bMax.x, bMax.y, bMax.z)
            let extent = simd_length(maxF - minF)
            if extent.isFinite && extent > 1e-4 {
                let mid = (minF + maxF) * 0.5
                container.position = SCNVector3(-mid.x, -mid.y, -mid.z)
                container.addChildNode(holder)
                coord.defaultExtent = max(0.35, extent)
                if !coord.hasFramedCamera {
                    coord.resetToDefaultCamera()
                    coord.hasFramedCamera = true
                }
                usedNativeUSDZ = true
            }
        }

        if !usedNativeUSDZ {
            let center = mesh.isEmpty ? SIMD3<Float>.zero : mesh.centroid()
            let contentNode: SCNNode
            if renderMode == .pointCloud && !pointCloud.isEmpty {
                contentNode = MeshTexturer.makePointCloudNode(cloud: pointCloud)
            } else {
                contentNode = MeshTexturer.makeSceneKitNode(mesh: mesh, renderMode: renderMode, textureImage: textureImage)
            }
            contentNode.name = "interactiveTarget"
            container.position = SCNVector3(-center.x, -center.y, -center.z)
            container.addChildNode(contentNode)
        }

        for spot in hotspotSuggestions {
            let pin = SCNSphere(radius: 0.014)
            let mat = SCNMaterial()
            mat.diffuse.contents = UIColor.systemOrange
            mat.emission.contents = UIColor.systemOrange.withAlphaComponent(0.6)
            pin.materials = [mat]
            let pinNode = SCNNode(geometry: pin)
            pinNode.position = SCNVector3(spot.center.x, spot.center.y, spot.center.z)
            container.addChildNode(pinNode)
        }

        if let heal = healSphere {
            let sphere = SCNSphere(radius: CGFloat(heal.radius))
            let mat = SCNMaterial()
            mat.diffuse.contents = UIColor(red: 0.18, green: 0.90, blue: 0.56, alpha: 0.24)
            mat.emission.contents = UIColor(red: 0.18, green: 0.90, blue: 0.56, alpha: 0.25)
            mat.isDoubleSided = true
            sphere.materials = [mat]
            let sphereNode = SCNNode(geometry: sphere)
            sphereNode.position = SCNVector3(heal.center.x, heal.center.y, heal.center.z)
            container.addChildNode(sphereNode)

            let wire = SCNSphere(radius: CGFloat(heal.radius * 1.005))
            let wMat = SCNMaterial()
            wMat.diffuse.contents = UIColor(red: 0.22, green: 0.98, blue: 0.65, alpha: 0.78)
            wMat.fillMode = .lines
            wMat.lightingModel = .constant
            wire.materials = [wMat]
            let wireNode = SCNNode(geometry: wire)
            wireNode.position = sphereNode.position
            container.addChildNode(wireNode)
        }

        scene.rootNode.addChildNode(container)

        if !usedNativeUSDZ && !mesh.isEmpty {
            let bounds = mesh.boundingBox()
            coord.defaultExtent = max(0.35, simd_length(bounds.max - bounds.min))
            if !coord.hasFramedCamera {
                coord.resetToDefaultCamera()
                coord.hasFramedCamera = true
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        weak var scnView: SCNView?
        weak var controller: ViewerCameraController?
        var onTapSurface: ((SIMD3<Float>) -> Void)?
        var hasFramedCamera = false
        var defaultExtent: Float = 1.2

        private var pivot = SIMD3<Float>.zero
        private var yaw: Float = -0.45
        private var pitch: Float = -0.35
        private var distance: Float = 1.6

        init(onTapSurface: ((SIMD3<Float>) -> Void)?, cameraController: ViewerCameraController?) {
            self.onTapSurface = onTapSurface
            super.init()
            attachController(cameraController)
        }

        func attachController(_ next: ViewerCameraController?) {
            controller = next
            guard let next else { return }
            next.resetHandler = { [weak self] in
                self?.resetToDefaultCamera()
            }
            next.moveHandler = { [weak self] fwd, right, up in
                self?.moveRelative(forward: fwd, right: right, up: up)
            }
        }

        private var currentMode: ViewerNavigationMode {
            controller?.mode ?? .orbit
        }

        private func cameraBasis() -> (forward: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>) {
            let fwd = simd_normalize(SIMD3<Float>(
                cos(pitch) * sin(yaw),
                sin(pitch),
                -cos(pitch) * cos(yaw)
            ))
            let worldUp = SIMD3<Float>(0, 1, 0)
            let rawRight = simd_cross(fwd, worldUp)
            let right = simd_length(rawRight) > 1e-5 ? simd_normalize(rawRight) : SIMD3<Float>(1, 0, 0)
            let up = simd_normalize(simd_cross(right, fwd))
            return (fwd, right, up)
        }

        func resetToDefaultCamera() {
            pivot = .zero
            yaw = -0.45
            pitch = -0.34
            distance = max(0.45, defaultExtent * 1.35)
            applyCameraTransform()
        }

        func moveRelative(forward: Float, right: Float, up: Float) {
            let basis = cameraBasis()
            let scale = max(0.12, defaultExtent * 0.14)
            pivot += basis.forward * (forward * scale)
                + basis.right * (right * scale)
                + SIMD3<Float>(0, up * scale, 0)
            applyCameraTransform()
        }

        private func applyCameraTransform() {
            guard let camNode = scnView?.pointOfView else { return }
            let basis = cameraBasis()
            let eye = pivot - basis.forward * distance
            camNode.position = SCNVector3(eye.x, eye.y, eye.z)
            camNode.look(at: SCNVector3(pivot.x, pivot.y, pivot.z))
        }

        @objc func handleOrbitOrLookPan(_ gesture: UIPanGestureRecognizer) {
            guard let scnView else { return }
            let t = gesture.translation(in: scnView)
            gesture.setTranslation(.zero, in: scnView)
            let sensitivity: Float = 0.0065

            if currentMode == .fly {
                // Keep eye position anchored and look around freely
                let oldBasis = cameraBasis()
                let eye = pivot - oldBasis.forward * distance
                yaw += Float(t.x) * sensitivity * 0.75
                pitch = simd_clamp(pitch + Float(t.y) * sensitivity * 0.75, -1.48, 1.48)
                let newBasis = cameraBasis()
                pivot = eye + newBasis.forward * distance
            } else {
                yaw -= Float(t.x) * sensitivity
                pitch = simd_clamp(pitch - Float(t.y) * sensitivity, -1.48, 1.48)
            }
            applyCameraTransform()
        }

        @objc func handleMovePan(_ gesture: UIPanGestureRecognizer) {
            guard let scnView else { return }
            let t = gesture.translation(in: scnView)
            gesture.setTranslation(.zero, in: scnView)
            let basis = cameraBasis()
            let panScale = max(0.0012, distance * 0.0022)
            // Dragging 2 fingers slides the 3D scene naturally in all axes
            pivot -= basis.right * (Float(t.x) * panScale)
            pivot += basis.up * (Float(t.y) * panScale)
            applyCameraTransform()
        }

        @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            let s = Float(gesture.scale)
            gesture.scale = 1.0
            guard s > 0.01 else { return }

            let basis = cameraBasis()
            if currentMode == .fly {
                let step = (s - 1.0) * max(0.35, defaultExtent * 0.55)
                pivot += basis.forward * step
            } else {
                let nextDist = distance / s
                if nextDist >= 0.18 {
                    distance = min(max(4.0, defaultExtent * 8.0), nextDist)
                } else {
                    // Past minimum orbit distance, glide forward straight through walls/interiors!
                    let push = 0.18 - nextDist
                    distance = 0.18
                    pivot += basis.forward * push
                }
            }
            applyCameraTransform()
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scnView else { return }
            let loc = gesture.location(in: scnView)
            let hits = scnView.hitTest(loc, options: [
                .searchMode: SCNHitTestSearchMode.closest.rawValue,
                .ignoreHiddenNodes: true
            ])
            if let hit = hits.first {
                let wc = hit.worldCoordinates
                pivot = SIMD3<Float>(wc.x, wc.y, wc.z)
                distance = max(0.28, min(distance, defaultExtent * 0.65))
                SCNTransaction.begin()
                SCNTransaction.animationDuration = 0.25
                applyCameraTransform()
                SCNTransaction.commit()
            } else {
                SCNTransaction.begin()
                SCNTransaction.animationDuration = 0.25
                resetToDefaultCamera()
                SCNTransaction.commit()
            }
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let scnView, let onTapSurface else { return }
            let loc = gesture.location(in: scnView)
            let hits = scnView.hitTest(loc, options: [
                .searchMode: SCNHitTestSearchMode.closest.rawValue,
                .ignoreHiddenNodes: true
            ])
            if let hit = hits.first(where: { $0.node.name == "interactiveTarget" || $0.node.name == "scanMeshNode" }) {
                let lc = hit.localCoordinates
                onTapSurface(SIMD3<Float>(lc.x, lc.y, lc.z))
            }
        }
    }
}
