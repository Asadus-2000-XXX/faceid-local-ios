import ARKit
import CoreImage
import Foundation
import simd

struct RoomCaptureStatus: Sendable {
    var photoCount = 0
    var triangleCount = 0
    var camera: SIMD3<Float>?
    var timestamp: TimeInterval = 0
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
    var previewChanged: (@Sendable ([LiveRoomPart], [UUID]) -> Void)?
    private let previewQueue = DispatchQueue(label: "FaceID.room-preview", qos: .userInitiated)
    private var previewBusy = false
    private var lastPreview: TimeInterval = 0
    private var dirty = Set<UUID>()
    private var renderedAt = [UUID: TimeInterval]()
    private var pendingRemovals = Set<UUID>()

    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var directory: URL?
    private var photos = [RoomPhoto]()
    private var anchors = [UUID: ARMeshAnchor]()
    private var triangles = 0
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

    func close() {
        queue.async {
            self.active = false
            self.photos.removeAll()
            self.anchors.removeAll()
            self.dirty.removeAll()
            self.renderedAt.removeAll()
            self.pendingRemovals.removeAll()
            if let directory = self.directory { try? FileManager.default.removeItem(at: directory) }
            self.directory = nil
        }
    }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) { update(anchors) }
    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) { update(anchors) }

    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        for a in anchors {
            if let removed = self.anchors.removeValue(forKey: a.identifier) {
                triangles -= removed.geometry.faces.count
                pendingRemovals.insert(a.identifier)
                renderedAt.removeValue(forKey: a.identifier)
                dirty.remove(a.identifier)
            }
        }
    }

    private func update(_ anchors: [ARAnchor]) {
        for case let anchor as ARMeshAnchor in anchors {
            triangles += anchor.geometry.faces.count - (self.anchors[anchor.identifier]?.geometry.faces.count ?? 0)
            self.anchors[anchor.identifier] = anchor
            pendingRemovals.remove(anchor.identifier)
            dirty.insert(anchor.identifier)
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        active = false
        interrupted?("LiDAR seansi to‘xtadi. " + error.localizedDescription)
    }

    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool { true }

    func sessionWasInterrupted(_ session: ARSession) {
        active = false
        interrupted?("Kamera seansi uzildi. Kuzatuv tiklanishi uchun oldingi joyga qarang.")
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard active, frame.timestamp - lastReport >= 0.28 else { return }
        let delta = frame.timestamp - lastReport
        lastReport = frame.timestamp
        var status = RoomCaptureStatus(photoCount: photos.count, triangleCount: triangles, timestamp: frame.timestamp)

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
        status.camera = position
        defer { updatePreview(near: position, at: frame.timestamp) }

        guard let depth = frame.sceneDepth.flatMap(Self.copyDepth) else {
            status.message = "LiDAR chuqurligi kutilmoqda."
            statusChanged?(status)
            return
        }
        let offsets: [Float] = [0.26, 0.5, 0.74]
        let foreground = offsets.flatMap { x in offsets.compactMap { y in depth.distance(at: SIMD2(x, y)) } }.sorted()
        let distance = foreground.dropFirst(foreground.count / 2).first

        if photos.count == Self.photoLimit {
            status.message = "Rangli kadrlar chegarasiga yetdi. Shu qismni saqlang."
        } else if tooFast || tooMuchRotation {
            status.message = "Sekinroq yuring va telefonni asta buring."
        } else if let light = frame.lightEstimate, light.ambientIntensity < 125 {
            status.message = "Qorong‘i. Ranglar tiniq chiqishi uchun chiroq yoqing."
        } else if foreground.count < 3 {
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
                status.photoCount = photos.count
                for (id, anchor) in self.anchors {
                    let p = anchor.transform.columns.3
                    if simd_distance(position, SIMD3(p.x, p.y, p.z)) < 3.3 { dirty.insert(id) }
                }
            } catch {
                status.message = "Rangli kadr yozilmadi. Telefon xotirasida bo‘sh joyni tekshiring."
            }
        }
        statusChanged?(status)
    }

    private func isNewView(position: SIMD3<Float>, forward: SIMD3<Float>, distance: Float) -> Bool {
        let spacing = max(0.10, min(0.30, distance * 0.13))
        return !photos.contains {
            simd_length_squared($0.position - position) < spacing * spacing && simd_dot($0.forward, forward) > 0.971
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

    private func updatePreview(near camera: SIMD3<Float>, at time: TimeInterval) {
        guard !previewBusy, time - lastPreview >= 0.40, !photos.isEmpty else { return }
        let candidates = dirty.compactMap { id -> (ARMeshAnchor, TimeInterval, Float)? in
            guard let anchor = anchors[id] else { return nil }
            let p = anchor.transform.columns.3
            return (anchor, renderedAt[id] ?? -.infinity, simd_distance(camera, SIMD3(p.x, p.y, p.z)))
        }.sorted {
            if $0.1 == $1.1 { return $0.2 < $1.2 }
            return $0.1 < $1.1
        }.prefix(3)
        let jobs = candidates.compactMap { candidate -> (UUID, RoomMeshChunk)? in
            let id = candidate.0.identifier
            dirty.remove(id)
            renderedAt[id] = time
            guard let chunk = Self.copyMesh(candidate.0) else { return nil }
            return (id, chunk)
        }
        let removed = Array(pendingRemovals)
        pendingRemovals.removeAll()
        guard !jobs.isEmpty || !removed.isEmpty else { return }
        lastPreview = time
        previewBusy = true
        let photos = self.photos
        previewQueue.async {
            let parts = jobs.map { id, chunk in
                var room = TexturedRoom()
                RoomTexturing.append(chunk, photos: photos, to: &room, candidateLimit: 18, hideCeilingAbove: camera.y + 0.38)
                return LiveRoomPart(id: id, room: room, photos: photos)
            }
            self.queue.async {
                self.previewBusy = false
                guard self.active else {
                    for (id, _) in jobs where self.anchors[id] != nil { self.dirty.insert(id) }
                    self.pendingRemovals.formUnion(removed)
                    return
                }
                self.previewChanged?(parts.filter { self.anchors[$0.id] != nil },
                                     removed.filter { self.anchors[$0] == nil })
            }
        }
    }

    func export(
        landmarks: [RoomOutline],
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
                guard room.texturedTriangles > 0 else { throw RoomScanError.noColor }
                progress(0.94)
                let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                let url = documents.appendingPathComponent("Uy-rangli-" + UUID().uuidString.prefix(8) + ".glb")
                try RoomGLB.write(room, photos: self.photos, to: url, landmarks: landmarks)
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
