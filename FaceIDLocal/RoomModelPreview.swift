import ImageIO
import SceneKit
import SwiftUI
import simd

struct RoomModelFile: Identifiable {
    let url: URL
    var id: URL { url }
}

struct RoomModelPreview: View {
    let file: URL
    @Environment(\.dismiss) private var dismiss
    @State private var model: RoomPreviewScene?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if let model {
                    SceneView(scene: model.scene, pointOfView: model.camera, options: [.allowsCameraControl])
                        .accessibilityLabel("Rangli uy modeli")
                } else if let error {
                    ContentUnavailableView("Model ochilmadi", systemImage: "cube",
                                           description: Text(error))
                } else {
                    ProgressView("Rangli model ochilmoqda")
                }
            }
            .navigationTitle("Rangli uy modeli")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Yopish") { dismiss() } } }
        }
        .task(id: file) {
            let job = Task.detached(priority: .userInitiated) { try RoomPreviewScene.load(file) }
            do {
                let view = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
                if !Task.isCancelled { model = view }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

private struct RoomPreviewScene: @unchecked Sendable {
    let scene: SCNScene
    let camera: SCNNode

    private struct Header: Decodable {
        struct Mesh: Decodable { let primitives: [Primitive] }
        struct Primitive: Decodable {
            let attributes: [String: Int]
            let material: Int
        }
        struct Accessor: Decodable {
            let bufferView: Int
            let count: Int
            let min: [Float]?
            let max: [Float]?
        }
        struct View: Decodable {
            let byteOffset: Int
            let byteLength: Int
        }
        struct Material: Decodable {
            struct PBR: Decodable {
                let baseColorTexture: TextureIndex?
                struct TextureIndex: Decodable { let index: Int }
            }
            let pbrMetallicRoughness: PBR
        }
        struct Texture: Decodable { let source: Int }
        struct Image: Decodable { let bufferView: Int }
        let meshes: [Mesh]
        let accessors: [Accessor]
        let bufferViews: [View]
        let materials: [Material]
        let images: [Image]?
        let textures: [Texture]?
    }

    static func load(_ file: URL) throws -> Self {
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        func word(_ offset: Int) -> Int {
            bytes.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }
        }
        guard bytes.count >= 28, word(0) == 0x46546C67, word(4) == 2, word(8) == bytes.count,
              word(16) == 0x4E4F534A else { throw RoomScanError.invalidModel }
        let jsonSize = word(12)
        guard jsonSize <= bytes.count - 28, word(24 + jsonSize) == 0x004E4942,
              word(20 + jsonSize) == bytes.count - (28 + jsonSize) else { throw RoomScanError.invalidModel }
        let header = try JSONDecoder().decode(Header.self, from: bytes.subdata(in: 20..<(20 + jsonSize)))
        let start = 28 + jsonSize
        func viewData(_ index: Int) throws -> Data {
            guard header.bufferViews.indices.contains(index) else { throw RoomScanError.invalidModel }
            let view = header.bufferViews[index]
            guard view.byteOffset >= 0, view.byteLength > 0, view.byteOffset <= bytes.count - start,
                  view.byteLength <= bytes.count - start - view.byteOffset else { throw RoomScanError.invalidModel }
            let origin = start + view.byteOffset
            return bytes.subdata(in: origin..<(origin + view.byteLength))
        }

        let maxTexture = max(192, min(1280, Int(sqrt(22_000_000 / Double(max(1, header.images?.count ?? 0))))))
        let scene = SCNScene()
        scene.background.contents = UIColor(white: 0.09, alpha: 1)
        var lower = SIMD3<Float>(repeating: .infinity)
        var upper = SIMD3<Float>(repeating: -.infinity)

        for primitive in header.meshes.flatMap(\.primitives) {
            try Task.checkCancellation()
            guard let index = primitive.attributes["POSITION"], header.accessors.indices.contains(index),
                  header.materials.indices.contains(primitive.material) else { throw RoomScanError.invalidModel }
            let accessor = header.accessors[index]
            guard let minimum = accessor.min, let maximum = accessor.max, minimum.count == 3, maximum.count == 3,
                  accessor.count >= 3, accessor.count <= 3 * RoomTexturing.triangleLimit,
                  accessor.count.isMultiple(of: 3) else { throw RoomScanError.invalidModel }
            lower = simd_min(lower, SIMD3(minimum[0], minimum[1], minimum[2]))
            upper = simd_max(upper, SIMD3(maximum[0], maximum[1], maximum[2]))
            let vertices = try viewData(accessor.bufferView)
            guard vertices.count == accessor.count * 20 else { throw RoomScanError.invalidModel }
            let positions = SCNGeometrySource(data: vertices, semantic: .vertex, vectorCount: accessor.count,
                                              usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4,
                                              dataOffset: 0, dataStride: 20)
            let uv = SCNGeometrySource(data: vertices, semantic: .texcoord, vectorCount: accessor.count,
                                       usesFloatComponents: true, componentsPerVector: 2, bytesPerComponent: 4,
                                       dataOffset: 12, dataStride: 20)
            var indices = Data(count: accessor.count * 4)
            indices.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                let buffer = raw.bindMemory(to: UInt32.self)
                for i in 0..<buffer.count { buffer[i] = UInt32(i) }
            }
            let element = SCNGeometryElement(data: indices, primitiveType: .triangles,
                                             primitiveCount: accessor.count / 3, bytesPerIndex: 4)
            let geometry = SCNGeometry(sources: [positions, uv], elements: [element])
            let material = SCNMaterial()
            material.lightingModel = .constant
            material.isDoubleSided = true
            material.diffuse.contents = UIColor(white: 0.35, alpha: 1)
            if let id = header.materials[primitive.material].pbrMetallicRoughness.baseColorTexture?.index,
               let textures = header.textures, textures.indices.contains(id),
               let images = header.images, images.indices.contains(textures[id].source) {
                let texture = try viewData(images[textures[id].source].bufferView)
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxTexture,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                if let source = CGImageSourceCreateWithData(texture as CFData, nil),
                   let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    material.diffuse.contents = image
                    var flip = SCNMatrix4MakeScale(1, -1, 1)
                    flip.m42 = 1
                    material.diffuse.contentsTransform = flip
                    material.diffuse.wrapS = .clamp
                    material.diffuse.wrapT = .clamp
                }
            }
            geometry.materials = [material]
            scene.rootNode.addChildNode(SCNNode(geometry: geometry))
        }
        let center = (lower + upper) / 2
        let radius = simd_length(upper - lower) / 2
        guard radius.isFinite, radius > 0 else { throw RoomScanError.invalidModel }
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.zNear = 0.03
        camera.camera?.zFar = Double(radius * 15 + 10)
        let position = center + radius * SIMD3<Float>(1.0, 1.32, 1.78)
        camera.position = SCNVector3(position.x, position.y, position.z)
        camera.look(at: SCNVector3(center.x, center.y, center.z))
        scene.rootNode.addChildNode(camera)
        return Self(scene: scene, camera: camera)
    }
}
