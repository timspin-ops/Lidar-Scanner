import SceneKit
import SwiftUI
import simd

struct SceneKitModelView: UIViewRepresentable {
    let mesh: ScanMesh
    let pointCloud: PointCloudData
    let renderMode: ScanViewRenderMode
    var healSphere: HealRegion? = nil
    var hotspotSuggestions: [HealRegion] = []
    var onTapSurface: ((SIMD3<Float>) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(onTapSurface: onTapSurface)
    }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero)
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = false
        view.antialiasingMode = .multisampling4X
        view.backgroundColor = UIColor(red: 0.043, green: 0.059, blue: 0.090, alpha: 1.0)

        let scene = SCNScene()
        view.scene = scene

        let camNode = SCNNode()
        camNode.name = "mainCamera"
        camNode.camera = SCNCamera()
        camNode.camera?.zNear = 0.01
        camNode.camera?.zFar = 80
        scene.rootNode.addChildNode(camNode)
        view.pointOfView = camNode

        let keyLight = SCNNode()
        keyLight.light = SCNLight()
        keyLight.light?.type = .directional
        keyLight.light?.intensity = 900
        keyLight.eulerAngles = SCNVector3(-Float.pi / 3, Float.pi / 4, 0)
        scene.rootNode.addChildNode(keyLight)

        let fillLight = SCNNode()
        fillLight.light = SCNLight()
        fillLight.light?.type = .directional
        fillLight.light?.intensity = 420
        fillLight.eulerAngles = SCNVector3(Float.pi / 4, -Float.pi * 0.75, 0)
        scene.rootNode.addChildNode(fillLight)

        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 460
        scene.rootNode.addChildNode(ambient)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)
        context.coordinator.scnView = view

        return view
    }

    func updateUIView(_ uiView: SCNView, context: Context) {
        context.coordinator.onTapSurface = onTapSurface
        guard let scene = uiView.scene else { return }

        // Remove previous content container
        scene.rootNode.childNode(withName: "modelContainer", recursively: false)?.removeFromParentNode()

        let container = SCNNode()
        container.name = "modelContainer"

        let center = mesh.isEmpty ? SIMD3<Float>.zero : mesh.centroid()
        let contentNode: SCNNode
        if renderMode == .pointCloud && !pointCloud.isEmpty {
            contentNode = MeshTexturer.makePointCloudNode(cloud: pointCloud)
        } else {
            contentNode = MeshTexturer.makeSceneKitNode(mesh: mesh, renderMode: renderMode)
        }
        contentNode.name = "interactiveTarget"
        container.position = SCNVector3(-center.x, -center.y, -center.z)
        container.addChildNode(contentNode)

        // Render suggested weak-spot pins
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

        // Render active Heal sphere overlay
        if let heal = healSphere {
            let sphere = SCNSphere(radius: CGFloat(heal.radius))
            let mat = SCNMaterial()
            mat.diffuse.contents = UIColor(red: 0.15, green: 0.94, blue: 0.65, alpha: 0.24)
            mat.emission.contents = UIColor(red: 0.15, green: 0.94, blue: 0.65, alpha: 0.25)
            mat.isDoubleSided = true
            sphere.materials = [mat]
            let sphereNode = SCNNode(geometry: sphere)
            sphereNode.position = SCNVector3(heal.center.x, heal.center.y, heal.center.z)
            container.addChildNode(sphereNode)

            let wire = SCNSphere(radius: CGFloat(heal.radius * 1.005))
            let wMat = SCNMaterial()
            wMat.diffuse.contents = UIColor(red: 0.22, green: 0.98, blue: 0.72, alpha: 0.75)
            wMat.fillMode = .lines
            wMat.lightingModel = .constant
            wire.materials = [wMat]
            let wireNode = SCNNode(geometry: wire)
            wireNode.position = sphereNode.position
            container.addChildNode(wireNode)
        }

        scene.rootNode.addChildNode(container)

        if !context.coordinator.hasFramedCamera && !mesh.isEmpty {
            let bounds = mesh.boundingBox()
            let extent = max(0.35, simd_length(bounds.max - bounds.min))
            let camDist = extent * 1.35
            if let camNode = scene.rootNode.childNode(withName: "mainCamera", recursively: false) {
                camNode.position = SCNVector3(camDist * 0.45, camDist * 0.35, camDist * 0.85)
                camNode.look(at: SCNVector3Zero)
            }
            context.coordinator.hasFramedCamera = true
        }
    }

    final class Coordinator: NSObject {
        weak var scnView: SCNView?
        var onTapSurface: ((SIMD3<Float>) -> Void)?
        var hasFramedCamera = false

        init(onTapSurface: ((SIMD3<Float>) -> Void)?) {
            self.onTapSurface = onTapSurface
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
