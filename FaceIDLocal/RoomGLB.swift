import Foundation

enum RoomScanError: LocalizedError {
    case noMesh
    case noColor
    case invalidModel
    case fileUnavailable

    var errorDescription: String? {
        switch self {
        case .noMesh: "Yetarli chuqurlik to‘planmadi. Devor va buyumlarni sekinroq, yaqindan yana skan qiling."
        case .noColor: "Rang chuqurlik bilan mos kelmadi. Yorug‘likni oshirib, bir nechta yaqin rakurs oling."
        case .invalidModel: "Bu rangli uy modeli ochilmadi."
        case .fileUnavailable: "Fayl yaratilmadi. Bo‘sh joyni tekshiring."
        }
    }
}

enum RoomGLB {
    static func write(_ room: TexturedRoom, photos: [RoomPhoto], to file: URL, landmarks: [RoomOutline] = []) throws {
        guard room.triangles > 0 else { throw RoomScanError.noMesh }
        let staged = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".tmp")
        guard FileManager.default.createFile(atPath: staged.path, contents: nil,
                  attributes: [.protectionKey: FileProtectionType.completeUnlessOpen]) else { throw RoomScanError.fileUnavailable }
        defer { try? FileManager.default.removeItem(at: staged) }
        let handle = try FileHandle(forWritingTo: staged)
        defer { try? handle.close() }

        var views = [[String: Any]](), accessors = [[String: Any]](), primitives = [[String: Any]]()
        var images = [[String: Any]](), textures = [[String: Any]](), materials = [[String: Any]]()
        var imageFiles = [URL]()
        var offset = 0
        let groups = room.groups.keys.sorted()
        func view(_ length: Int, fields: [String: Any] = [:]) -> Int {
            let id = views.count
            var value = fields
            value["buffer"] = 0
            value["byteOffset"] = offset
            value["byteLength"] = length
            views.append(value)
            offset += aligned(length)
            return id
        }
        for group in groups {
            let values = room.groups[group, default: []]
            let geometry = view(values.count * 4, fields: ["byteStride": 20, "target": 34962])
            let positionIndex = accessors.count
            var lo = [Float](repeating: .infinity, count: 3)
            var hi = [Float](repeating: -.infinity, count: 3)
            for i in stride(from: 0, to: values.count, by: 5) {
                for axis in 0..<3 {
                    lo[axis] = min(lo[axis], values[i + axis])
                    hi[axis] = max(hi[axis], values[i + axis])
                }
            }
            let count = values.count / 5
            accessors.append(["bufferView": geometry, "byteOffset": 0, "componentType": 5126,
                              "count": count, "type": "VEC3", "min": lo, "max": hi])
            accessors.append(["bufferView": geometry, "byteOffset": 12, "componentType": 5126,
                              "count": count, "type": "VEC2"])
            let material = materials.count
            var pbr: [String: Any] = ["metallicFactor": 0, "roughnessFactor": 1]
            if group == RoomTexturing.neutral {
                pbr["baseColorFactor"] = [0.22, 0.24, 0.26, 1.0]
            } else {
                let url = photos[group].jpeg
                imageFiles.append(url)
                pbr["baseColorTexture"] = ["index": textures.count]
                textures.append(["source": textures.count, "sampler": 0])
            }
            materials.append(["doubleSided": true, "pbrMetallicRoughness": pbr,
                              "extensions": ["KHR_materials_unlit": [String: Any]()]])
            primitives.append(["attributes": ["POSITION": positionIndex, "TEXCOORD_0": positionIndex + 1],
                               "material": material, "mode": 4])
        }
        for image in imageFiles {
            guard let size = try image.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
                throw RoomScanError.fileUnavailable
            }
            images.append(["bufferView": view(size), "mimeType": "image/jpeg"])
        }
        var metadata: [String: Any] = [
            "scan": "textured LiDAR scene", "triangles": room.triangles, "texturedTriangles": room.texturedTriangles
        ]
        if !landmarks.isEmpty {
            metadata["landmarks"] = landmarks.map { item -> [String: Any] in
                let world = item.transform
                let columns = [world.columns.0, world.columns.1, world.columns.2, world.columns.3]
                return ["kind": item.kind.rawValue, "transform": columns.flatMap { [$0.x, $0.y, $0.z, $0.w] },
                        "dimensionsMeters": [item.dimensions.x, item.dimensions.y, item.dimensions.z]]
            }
        }
        var gltf: [String: Any] = [
            "asset": ["version": "2.0", "generator": "FaceID Local", "extras": metadata],
            "extensionsUsed": ["KHR_materials_unlit"], "scene": 0, "scenes": [["nodes": [0]]],
            "nodes": [["mesh": 0]], "meshes": [["primitives": primitives]],
            "buffers": [["byteLength": offset]], "bufferViews": views,
            "accessors": accessors, "materials": materials
        ]
        if !images.isEmpty {
            gltf["images"] = images
            gltf["textures"] = textures
            gltf["samplers"] = [["wrapS": 33071, "wrapT": 33071, "minFilter": 9987, "magFilter": 9729]]
        }
        var json = try JSONSerialization.data(withJSONObject: gltf, options: [.sortedKeys])
        json.append(Data(repeating: 32, count: aligned(json.count) - json.count))
        let size = 28 + json.count + offset
        guard size < Int(UInt32.max) else { throw RoomScanError.fileUnavailable }
        try writeWords([0x46546C67, 2, UInt32(size), UInt32(json.count), 0x4E4F534A], to: handle)
        try handle.write(contentsOf: json)
        try writeWords([UInt32(offset), 0x004E4942], to: handle)
        for key in groups {
            try room.groups[key, default: []].withUnsafeBytes { try handle.write(contentsOf: Data($0)) }
        }
        for photo in imageFiles {
            let image = try Data(contentsOf: photo, options: .mappedIfSafe)
            try handle.write(contentsOf: image)
            try handle.write(contentsOf: Data(repeating: 0, count: aligned(image.count) - image.count))
        }
        try handle.close()
        try FileManager.default.moveItem(at: staged, to: file)
    }

    private static func aligned(_ length: Int) -> Int { (length + 3) & ~3 }

    private static func writeWords(_ words: [UInt32], to file: FileHandle) throws {
        try words.map(\.littleEndian).withUnsafeBytes { try file.write(contentsOf: Data($0)) }
    }
}
