import ARKit
import ImageIO
import RealityKit
import SceneKit
import SwiftUI
import UIKit
import simd

struct LiveRoomPart: Sendable {
    let id: UUID
    let room: TexturedRoom
    let photos: [RoomPhoto]
}

@MainActor
final class LiveRoomModel: ObservableObject {
    @Published private(set) var hasGeometry = false
    let scene = SCNScene()
    let camera = SCNNode()
    private var patches = [UUID: SCNNode]()
    private let materials = NSCache<NSURL, SCNMaterial>()
    private let grey = RoomMeshRendering.material(image: nil)

    init() {
        scene.background.contents = UIColor(red: 0.07, green: 0.09, blue: 0.11, alpha: 1)
        camera.camera = SCNCamera()
        camera.camera?.zNear = 0.015
        camera.camera?.fieldOfView = 45
        scene.rootNode.addChildNode(camera)
        materials.countLimit = 160
    }

    func apply(_ parts: [LiveRoomPart], removing: [UUID]) {
        for id in removing { patches.removeValue(forKey: id)?.removeFromParentNode() }
        for patch in parts {
            patches.removeValue(forKey: patch.id)?.removeFromParentNode()
            let node = SCNNode()
            for (key, packed) in patch.room.groups where !packed.isEmpty {
                let material = key == RoomTexturing.neutral ? grey : colored(patch.photos[key].jpeg)
                let bytes = packed.withUnsafeBytes { Data($0) }
                node.addChildNode(SCNNode(geometry: RoomMeshRendering.geometry(bytes, count: packed.count / 5, material: material)))
            }
            if !node.childNodes.isEmpty {
                patches[patch.id] = node
                scene.rootNode.addChildNode(node)
            }
        }
        if hasGeometry != !patches.isEmpty { hasGeometry = !patches.isEmpty }
        guard hasGeometry else { return }
        var low = SIMD3<Float>(repeating: .infinity), high = SIMD3<Float>(repeating: -.infinity)
        for patch in patches.values {
            let bounds = patch.boundingBox
            low = simd_min(low, SIMD3(bounds.min.x, bounds.min.y, bounds.min.z))
            high = simd_max(high, SIMD3(bounds.max.x, bounds.max.y, bounds.max.z))
        }
        let center = (low + high) / 2
        let radius = max(0.45, simd_length(high - low) / 2)
        guard radius.isFinite else { return }
        let eye = center + radius * SIMD3<Float>(1.10, 1.86, 1.78)
        SCNTransaction.begin()
        SCNTransaction.animationDuration = UIAccessibility.isReduceMotionEnabled ? 0 : 0.22
        camera.position = SCNVector3(eye.x, eye.y, eye.z)
        camera.look(at: SCNVector3(center.x, center.y, center.z))
        camera.camera?.zFar = Double(radius * 15 + 6)
        SCNTransaction.commit()
    }

    private func colored(_ file: URL) -> SCNMaterial {
        if let saved = materials.object(forKey: file as NSURL) { return saved }
        let image = CGImageSourceCreateWithURL(file as CFURL, nil).flatMap {
            RoomMeshRendering.thumbnail($0, maxSize: 320)
        }
        let material = RoomMeshRendering.material(image: image)
        if image != nil { materials.setObject(material, forKey: file as NSURL) }
        return material
    }
}

enum RoomMeshRendering {
    static func geometry(_ data: Data, count: Int, material: SCNMaterial) -> SCNGeometry {
        let positions = SCNGeometrySource(data: data, semantic: .vertex, vectorCount: count,
                                          usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4,
                                          dataOffset: 0, dataStride: 20)
        let uv = SCNGeometrySource(data: data, semantic: .texcoord, vectorCount: count,
                                   usesFloatComponents: true, componentsPerVector: 2, bytesPerComponent: 4,
                                   dataOffset: 12, dataStride: 20)
        var indices = Data(count: count * 4)
        indices.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let buffer = raw.bindMemory(to: UInt32.self)
            for i in 0..<buffer.count { buffer[i] = UInt32(i) }
        }
        let element = SCNGeometryElement(data: indices, primitiveType: .triangles,
                                         primitiveCount: count / 3, bytesPerIndex: 4)
        let geometry = SCNGeometry(sources: [positions, uv], elements: [element])
        geometry.materials = [material]
        return geometry
    }

    static func material(image: CGImage?) -> SCNMaterial {
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.isDoubleSided = true
        if let image {
            material.diffuse.contents = image
            var flip = SCNMatrix4MakeScale(1, -1, 1)
            flip.m42 = 1
            material.diffuse.contentsTransform = flip
            material.diffuse.wrapS = .clamp
            material.diffuse.wrapT = .clamp
        } else {
            material.diffuse.contents = UIColor(white: 0.34, alpha: 1)
        }
        return material
    }

    static func thumbnail(_ source: CGImageSource, maxSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

struct HouseCamera: UIViewRepresentable {
    let session: ARSession
    let outlines: [RoomOutline]
    let running: Bool

    func makeUIView(context: Context) -> RoomCameraDisplay { RoomCameraDisplay(session: session) }

    func updateUIView(_ view: RoomCameraDisplay, context: Context) {
        view.outlines = outlines
        view.running = running
    }

    static func dismantleUIView(_ view: RoomCameraDisplay, coordinator: Void) { view.stopDisplayLink() }
}

final class RoomCameraDisplay: UIView {
    private let ar: ARView
    private let wallLines = CAShapeLayer()
    private let featureLines = CAShapeLayer()
    private var link: CADisplayLink?
    private var labels = [UILabel]()
    var outlines = [RoomOutline]()
    var running = true

    init(session: ARSession) {
        ar = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        super.init(frame: .zero)
        ar.session = session
        clipsToBounds = true
        addSubview(ar)
        for (index, shape) in [wallLines, featureLines].enumerated() {
            shape.fillColor = nil
            shape.strokeColor = UIColor.white.withAlphaComponent(index == 0 ? 0.77 : 1).cgColor
            shape.lineWidth = index == 0 ? 1.35 : 2.1
            shape.lineCap = .round
            shape.lineJoin = .round
            shape.shadowColor = UIColor.black.cgColor
            shape.shadowOffset = .zero
            shape.shadowOpacity = 0.8
            shape.shadowRadius = 1.1
            layer.addSublayer(shape)
        }
        for _ in 0..<5 {
            let label = UILabel()
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            label.textColor = .white
            label.textAlignment = .center
            label.backgroundColor = UIColor.black.withAlphaComponent(0.75)
            label.layer.cornerRadius = 7
            label.clipsToBounds = true
            label.isHidden = true
            addSubview(label)
            labels.append(label)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        ar.frame = bounds
        wallLines.frame = bounds
        featureLines.frame = bounds
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopDisplayLink() }
        else if link == nil {
            let display = CADisplayLink(target: self, selector: #selector(renderLines))
            display.preferredFramesPerSecond = 30
            display.add(to: .main, forMode: .common)
            link = display
        }
    }

    func stopDisplayLink() {
        link?.invalidate()
        link = nil
    }

    @objc private func renderLines() {
        let walls = UIBezierPath()
        let features = UIBezierPath()
        for label in labels { label.isHidden = true }
        defer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            wallLines.path = walls.cgPath
            featureLines.path = features.cgPath
            CATransaction.commit()
        }
        guard running, !outlines.isEmpty, bounds.width > 1, bounds.height > 1, let frame = ar.session.currentFrame else { return }
        let camera = frame.camera
        let t = camera.transform
        let eye = SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        let forward = -SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z)
        let orientation = window?.windowScene?.interfaceOrientation ?? .portrait
        let viewport = bounds.size
        let safe = bounds.insetBy(dx: 4, dy: 10)
        let draw = outlines.filter { simd_distance_squared($0.center, eye) < 100 }
        var annotations = [(position: CGPoint, distance: Float, text: String)]()
        func projection(_ world: SIMD3<Float>) -> CGPoint {
            camera.projectPoint(world, orientation: orientation, viewportSize: viewport)
        }
        for shape in draw {
            let points = shape.corners
            let depths = points.map { simd_dot($0 - eye, forward) }
            let path = shape.kind == .wall ? walls : features
            for index in 0..<4 {
                let next = (index + 1) % 4
                let a = depths[index], b = depths[next]
                let near: Float = 0.11
                if a < near, b < near { continue }
                let p = a < near ? points[index] + (points[next] - points[index]) * ((near - a) / (b - a)) : points[index]
                let q = b < near ? points[next] + (points[index] - points[next]) * ((near - b) / (a - b)) : points[next]
                let start = projection(p), end = projection(q)
                if start.x.isFinite, start.y.isFinite, end.x.isFinite, end.y.isFinite {
                    path.move(to: start)
                    path.addLine(to: end)
                }
            }
            if let text = shape.kind.label, simd_dot(shape.center - eye, forward) > 0.4 {
                let position = projection(shape.center)
                if safe.contains(position) { annotations.append((position, simd_distance_squared(shape.center, eye), text)) }
            }
        }
        var boxes = [CGRect]()
        for item in annotations.sorted(by: { $0.distance < $1.distance }) where boxes.count < labels.count {
            let label = labels[boxes.count]
            label.text = item.text
            let width = label.intrinsicContentSize.width + 16
            let box = CGRect(x: item.position.x - width / 2, y: item.position.y - 11, width: width, height: 22)
            guard safe.contains(box), !boxes.contains(where: { $0.intersects(box) }) else { continue }
            label.frame = box.integral
            label.isHidden = false
            boxes.append(box)
        }
    }
}
