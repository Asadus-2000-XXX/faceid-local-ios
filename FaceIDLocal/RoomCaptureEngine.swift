import ARKit
import CoreImage
import Foundation

enum RoomGuide: Int, CaseIterable {
    case walls, floor, ceiling, details

    var title: String {
        switch self {
        case .walls: "Devorlar"
        case .floor: "Pol"
        case .ceiling: "Shift"
        case .details: "Detallar"
        }
    }

    var instruction: String {
        switch self {
        case .walls: "Xona bo‘ylab yuring. Devor, burchak va eshiklarni ikki tomondan ko‘rsating."
        case .floor: "Kamerani pastga tuting. Pol va gilamni sekin, ustma-ust kadrlar bilan oling."
        case .ceiling: "Kamerani yuqoriga tuting. Shift va yuqori burchaklardan asta o‘ting."
        case .details: "Gilam naqshi, mebel va tokchalarga 40–120 sm yaqinlashib, ikki tomondan sekin skan qiling."
        }
    }

    func matches(direction: SIMD3<Float>, distance: Float) -> Bool {
        switch self {
        case .walls: abs(direction.y) < 0.55
        case .floor: direction.y < -0.28
        case .ceiling: direction.y > 0.28
        case .details: (0.35...1.45).contains(distance)
        }
    }
}

struct RoomCaptureStatus: Sendable {
    var photoCount = 0
    var triangleCount = 0
    var guideFrames = 0
    var tiles = [Bool](repeating: false, count: 9)
    var distance: Float?
    var message = ""
}

struct RoomScanReport: Sendable {
    let file: URL
    let triangles: Int
    let textured: Int
    let clipped: Bool
}

final class RoomCaptureEngine: NSObject, ARSessionDelegate, @unchecked Sendable {
    static let photoLimit = 480
    let queue = DispatchQueue(label: "FaceID.room-capture", qos: .userInitiated)
    var statusChanged: (@Sendable (RoomCaptureStatus) -> Void)?
    var interrupted: (@Sendable (String) -> Void)?

    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var directory: URL?
    private var photos = [RoomPhoto]()
    private var anchors = [UUID: ARMeshAnchor]()
    private var triangles = 0
    private var guide = RoomGuide.walls
    private var guideFrames = 0
    private var active = false
    private var lastReport: TimeInterval = 0
    private var lastPhoto: TimeInterval = 0
    private var lastPosition: SIMD3<Float>?
    private var lastDirection: SIMD3<Float>?

    func start(directory: URL) {
        queue.async {
            self.directory = directory
            self.active = true
        }
    }

    func setActive(_ active: Bool) {
        queue.async {
            self.active = active
            self.lastPosition = nil
            self.lastDirection = nil
        }
    }

    func setGuide(_ guide: RoomGuide) {
        queue.async {
            self.guide = guide
            self.guideFrames = 0
        }
    }

    func close() {
        queue.async {
            self.active = false
            self.photos.removeAll()
            self.anchors.removeAll()
            if let directory = self.directory { try? FileManager.default.removeItem(at: directory) }
            self.directory = nil
        }
    }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) { update(anchors) }
    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) { update(anchors) }

    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        for a in anchors {
            if let removed = self.anchors.removeValue(forKey: a.identifier) { triangles -= removed.geometry.faces.count }
        }
    }

    private func update(_ anchors: [ARAnchor]) {
        for case let anchor as ARMeshAnchor in anchors {
            triangles += anchor.geometry.faces.count - (self.anchors[anchor.identifier]?.geometry.faces.count ?? 0)
            self.anchors[anchor.identifier] = anchor
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        active = false
        interrupted?("LiDAR seansi to‘xtadi. " + error.localizedDescription)
    }

    func sessionWasInterrupted(_ session: ARSession) {
        active = false
        interrupted?("Kamera seansi uzildi. Kuzatuv tiklanishi uchun oldingi joyga qarang.")
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard active, frame.timestamp - lastReport >= 0.28 else { return }
        let delta = frame.timestamp - lastReport
        lastReport = frame.timestamp
        var status = RoomCaptureStatus(photoCount: photos.count, triangleCount: triangles, guideFrames: guideFrames)

        switch frame.camera.trackingState {
        case .normal: break
        case .notAvailable:
            status.message = "Kamera kuzatuvi tayyorlanmoqda."
            statusChanged?(status)
            return
        case .limited(let reason):
            switch reason {
            case .excessiveMotion: status.message = "Harakatni sekinlashtiring."
            case .insufficientFeatures: status.message = "Chiroqni yoqing yoki naqshli sirtga qarating."
            case .relocalizing: status.message = "Oldin skan qilingan burchakka qayting."
            default: status.message = "Atrofni sekin ko‘rsating."
            }
            statusChanged?(status)
            return
        }
        let camera = frame.camera
        let position = SIMD3(camera.transform.columns.3.x, camera.transform.columns.3.y, camera.transform.columns.3.z)
        let forward = -SIMD3(camera.transform.columns.2.x, camera.transform.columns.2.y, camera.transform.columns.2.z)
        let tooFast = lastPosition.map { simd_distance($0, position) > Float(delta) * 0.95 } ?? false
        let tooMuchRotation = lastDirection.map { simd_dot(forward, $0) < cos(min(1.4, Float(delta) * 1.3)) } ?? false
        lastPosition = position
        lastDirection = forward

        guard let depth = frame.sceneDepth.flatMap(Self.copyDepth) else {
            status.message = "LiDAR chuqurligi kutilmoqda."
            statusChanged?(status)
            return
        }
        // The capture view is portrait; rotate the native landscape image's 3×3 quality samples into screen order.
        var centers = [Float]()
        for row in 0..<3 {
            for col in 0..<3 {
                var samples = [Float]()
                for dy in [-0.06 as Float, 0, 0.06] {
                    for dx in [-0.06 as Float, 0, 0.06] {
                        let x = (Float(row) + 0.5) / 3 + dy
                        let y = 1 - (Float(col) + 0.5) / 3 - dx
                        if let z = depth.distance(at: SIMD2(x, y)) { samples.append(z) }
                    }
                }
                status.tiles[row * 3 + col] = samples.count >= 5
                if row == 1 && col == 1 { centers = samples }
            }
        }
        let distance = centers.sorted().dropFirst(centers.count / 2).first
        status.distance = distance

        if photos.count == Self.photoLimit {
            status.message = "Rangli kadrlar chegarasiga yetdi. Shu qismni saqlang."
        } else if tooFast || tooMuchRotation {
            status.message = "Sekinroq yuring va telefonni asta buring."
        } else if let light = frame.lightEstimate, light.ambientIntensity < 125 {
            status.message = "Qorong‘i. Ranglar tiniq chiqishi uchun chiroq yoqing."
        } else if status.tiles.filter({ $0 }).count < 2 || distance == nil {
            status.message = "Markazda chuqurlik kam. Sirtga yaqinlashib, boshqa burchakdan oling."
        } else if frame.timestamp - lastPhoto >= 0.38, let distance, let directory,
                  isNewView(position: position, forward: forward, distance: distance) {
            let source = CIImage(cvPixelBuffer: frame.capturedImage)
            let resize = min(1, 1920 / max(source.extent.width, source.extent.height))
            let image = source.transformed(by: CGAffineTransform(scaleX: resize, y: resize))
            let quality = CIImageRepresentationOption(rawValue: "kCGImageDestinationLossyCompressionQuality")
            let file = directory.appendingPathComponent("\(photos.count).jpg")
            do {
                guard let jpeg = context.jpegRepresentation(of: image, colorSpace: colorSpace, options: [quality: 0.90]) else {
                    throw RoomScanError.fileUnavailable
                }
                try jpeg.write(to: file, options: .completeFileProtectionUnlessOpen)
                let size = camera.imageResolution
                let k = camera.intrinsics
                photos.append(RoomPhoto(jpeg: file, position: position, forward: forward,
                                        view: camera.viewMatrix(for: .landscapeRight),
                                        focal: SIMD2(k.columns.0.x / Float(size.width), k.columns.1.y / Float(size.height)),
                                        principal: SIMD2(k.columns.2.x / Float(size.width), k.columns.2.y / Float(size.height)),
                                        depth: depth))
                lastPhoto = frame.timestamp
                if guide.matches(direction: forward, distance: distance) { guideFrames += 1 }
                status.photoCount = photos.count
                status.guideFrames = guideFrames
            } catch {
                status.message = "Rangli kadr yozilmadi. Telefon xotirasida bo‘sh joyni tekshiring."
            }
        }
        statusChanged?(status)
    }

    private func isNewView(position: SIMD3<Float>, forward: SIMD3<Float>, distance: Float) -> Bool {
        let spacing = max(0.12, min(0.34, distance * 0.15))
        return !photos.contains {
            simd_length_squared($0.position - position) < spacing * spacing && simd_dot($0.forward, forward) > 0.960
        }
    }

    private static func copyDepth(_ data: ARDepthData) -> RoomDepthGrid? {
        let depth = data.depthMap
        guard let confidence = data.confidenceMap,
              CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32,
              CVPixelBufferGetPixelFormatType(confidence) == kCVPixelFormatType_OneComponent8 else { return nil }
        guard CVPixelBufferLockBaseAddress(depth, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(depth, .readOnly) }
        guard CVPixelBufferLockBaseAddress(confidence, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(confidence, .readOnly) }
        let width = CVPixelBufferGetWidth(depth), height = CVPixelBufferGetHeight(depth)
        guard CVPixelBufferGetWidth(confidence) == width, CVPixelBufferGetHeight(confidence) == height,
              let depthBase = CVPixelBufferGetBaseAddress(depth), let confidenceBase = CVPixelBufferGetBaseAddress(confidence) else { return nil }
        let depthStride = CVPixelBufferGetBytesPerRow(depth), confidenceStride = CVPixelBufferGetBytesPerRow(confidence)
        var values = [UInt16](repeating: 0, count: height * width)
        for y in 0..<height {
            let depths = depthBase.advanced(by: y * depthStride).assumingMemoryBound(to: Float32.self)
            let grades = confidenceBase.advanced(by: y * confidenceStride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let z = depths[x]
                if grades[x] >= 1, z.isFinite, z >= 0.22, z <= 5 {
                    values[y * width + x] = UInt16(z * 1000)
                }
            }
        }
        return RoomDepthGrid(width: width, height: height, millimeters: values)
    }

    func export(
        progress: @escaping @Sendable (Double) -> Void,
        completion: @escaping @Sendable (Result<RoomScanReport, Error>) -> Void
    ) {
        queue.async {
            self.active = false
            do {
                let mesh = self.anchors.values.sorted { $0.identifier.uuidString < $1.identifier.uuidString }
                var room = TexturedRoom()
                for (i, anchor) in mesh.enumerated() {
                    guard room.triangles < RoomTexturing.triangleLimit else { break }
                    if let chunk = Self.copyMesh(anchor) {
                        RoomTexturing.append(chunk, photos: self.photos, to: &room)
                    }
                    if i % 5 == 0 { progress(0.9 * Double(i + 1) / Double(mesh.count)) }
                }
                guard room.triangles >= 40 else { throw RoomScanError.noMesh }
                progress(0.94)
                let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                let url = documents.appendingPathComponent("Uy-rangli-" + UUID().uuidString.prefix(8) + ".glb")
                try RoomGLB.write(room, photos: self.photos, to: url)
                completion(.success(RoomScanReport(file: url, triangles: room.triangles, textured: room.texturedTriangles,
                                                   clipped: room.triangles == RoomTexturing.triangleLimit && self.triangles > room.triangles)))
            } catch {
                completion(.failure(error))
            }
        }
    }

    private static func copyMesh(_ anchor: ARMeshAnchor) -> RoomMeshChunk? {
        let geometry = anchor.geometry
        let source = geometry.vertices
        let faces = geometry.faces
        let indexSize = faces.bytesPerIndex
        guard source.count > 0, source.stride >= 12, faces.indexCountPerPrimitive == 3,
              indexSize == 2 || indexSize == 4 else { return nil }
        let vert = source.buffer.contents().advanced(by: source.offset)
        let ind = faces.buffer.contents()
        guard source.offset + (source.count - 1) * source.stride + 12 <= source.buffer.length,
              faces.count * 3 * indexSize <= faces.buffer.length else { return nil }
        let vertices = (0..<source.count).map { index -> SIMD3<Float> in
            let p = vert.advanced(by: index * source.stride)
            let local = SIMD4(p.loadUnaligned(as: Float.self),
                              p.loadUnaligned(fromByteOffset: 4, as: Float.self),
                              p.loadUnaligned(fromByteOffset: 8, as: Float.self), 1)
            let world = anchor.transform * local
            return SIMD3(world.x, world.y, world.z)
        }
        let indices = (0..<(faces.count * 3)).map { index -> UInt32 in
            if indexSize == 2 { return UInt32(ind.loadUnaligned(fromByteOffset: index * 2, as: UInt16.self)) }
            return ind.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)
        }
        return RoomMeshChunk(vertices: vertices, indices: indices)
    }
}
