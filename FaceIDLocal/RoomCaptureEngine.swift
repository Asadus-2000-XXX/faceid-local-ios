import ARKit
import CoreImage
import Foundation
import simd

struct RoomCaptureStatus: Sendable {
    var photoCount = 0
    var triangleCount = 0
    var camera: SIMD3<Float>?
    var timestamp: TimeInterval = 0
    var hasSensorDepth = false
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
    private var rawSurface = RoomDepthFusion.MeasuredSurface()
    private var rawPreviewIDs = [UUID]()
    private var nextDepthRepair = 0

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
            self.rawSurface = RoomDepthFusion.MeasuredSurface()
            self.rawPreviewIDs.removeAll()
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
        if triangles == 0 { update(frame.anchors) }
        var status = RoomCaptureStatus(photoCount: photos.count, triangleCount: max(triangles, rawSurface.room.triangles),
                                       timestamp: frame.timestamp)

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

        let sensorDepth = frame.sceneDepth.flatMap(Self.copyDepth) ?? frame.smoothedSceneDepth.flatMap(Self.copyDepth)
        status.hasSensorDepth = sensorDepth != nil
        let offsets: [Float] = [0.26, 0.5, 0.74]
        let foreground = offsets.flatMap { x in offsets.compactMap { y in sensorDepth?.distance(at: SIMD2(x, y)) } }.sorted()
        let distance = foreground.dropFirst(foreground.count / 2).first ?? 1.2

        if triangles < 40 && sensorDepth == nil {
            status.message = "Rang olinmoqda. LiDAR to‘ri hali kelmadi."
        }
        if let light = frame.lightEstimate, light.ambientIntensity < 125 {
            status.message = "Ranglar tiniq chiqishi uchun chiroq yoqing."
        }
        if photos.count == Self.photoLimit {
            status.message = "Rangli kadrlar chegarasiga yetdi. Uyni saqlang."
        } else if !photos.isEmpty && (tooFast || tooMuchRotation) {
            status.message = "Sekinroq yuring va telefonni asta buring."
        } else if frame.timestamp - lastPhoto >= 0.38, let directory,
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
                let photo = RoomPhoto(jpeg: file, position: position, forward: forward,
                                      view: camera.viewMatrix(for: .landscapeRight),
                                      focal: SIMD2(k.columns.0.x / Float(size.width), k.columns.1.y / Float(size.height)),
                                      principal: SIMD2(k.columns.2.x / Float(size.width), k.columns.2.y / Float(size.height)),
                                      depth: sensorDepth)
                if sensorDepth != nil, triangles < 40 {
                    addRawPreview(photo, id: photos.count, retainsPreview: triangles < 40)
                }
                let completed = sensorDepth == nil ? (depthFromMesh(photo).map { photo.usingDepth($0) } ?? photo) : photo
                photos.append(completed)
                lastPhoto = frame.timestamp
                status.photoCount = photos.count
                status.triangleCount = max(triangles, rawSurface.room.triangles)
                dirtyNearby(position)
            } catch {
                status.message = "Rangli kadr yozilmadi. Telefon xotirasida bo‘sh joyni tekshiring."
            }
        }
        if triangles >= 40 {
            if !rawPreviewIDs.isEmpty {
                previewChanged?([], rawPreviewIDs)
                rawPreviewIDs.removeAll()
            }
            if photos.count > 0, nextDepthRepair < photos.count {
                let index = nextDepthRepair
                nextDepthRepair += 1
                let photo = photos[index]
                if photo.depth == nil, let depth = depthFromMesh(photo) {
                    photos[index] = photo.usingDepth(depth)
                    dirtyNearby(photo.position)
                }
            }
        }
        statusChanged?(status)
    }

    private func addRawPreview(_ photo: RoomPhoto, id: Int, retainsPreview: Bool) {
        if let surface = rawSurface.add(photo: photo, id: id), retainsPreview {
            let uuid = UUID()
            rawPreviewIDs.append(uuid)
            previewChanged?([LiveRoomPart(id: uuid, room: surface, photos: photos + [photo])], [])
        }
    }

    private func dirtyNearby(_ position: SIMD3<Float>) {
        for (id, anchor) in anchors {
            let p = anchor.transform.columns.3
            if simd_distance(position, SIMD3(p.x, p.y, p.z)) < 3.8 { dirty.insert(id) }
        }
    }

    private struct LocatedMesh {
        let center: SIMD3<Float>
        let chunk: RoomMeshChunk
    }

    private static func location(_ anchor: ARMeshAnchor) -> SIMD3<Float> {
        let t = anchor.transform.columns.3
        return SIMD3(t.x, t.y, t.z)
    }

    private func depthFromMesh(_ photo: RoomPhoto) -> RoomDepthGrid? {
        let nearby = anchors.values.compactMap { anchor -> (ARMeshAnchor, Float)? in
            let offset = Self.location(anchor) - photo.position
            let d = simd_length_squared(offset)
            return d < 34 && simd_dot(offset, photo.forward) > -0.65 ? (anchor, d) : nil
        }.sorted { $0.1 < $1.1 }.prefix(20)
        let chunks = nearby.compactMap { Self.copyMesh($0.0) }
        return RoomDepthFusion.rasterDepth(photo: photo, chunks: chunks)
    }

    private func isNewView(position: SIMD3<Float>, forward: SIMD3<Float>, distance: Float) -> Bool {
        let spacing = max(0.10, min(0.30, distance * 0.13))
        return !photos.contains {
            simd_length_squared($0.position - position) < spacing * spacing && simd_dot($0.forward, forward) > 0.971
        }
    }

    private static func copyDepth(_ data: ARDepthData) -> RoomDepthGrid? {
        RoomDepthReader.read(data.depthMap, confidence: data.confidenceMap)
    }

    private func updatePreview(near camera: SIMD3<Float>, at time: TimeInterval) {
        guard !previewBusy, time - lastPreview >= 0.40 else { return }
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
                    .compactMap { anchor in Self.copyMesh(anchor).map { LocatedMesh(center: Self.location(anchor), chunk: $0) } }
                var photos = self.photos
                if self.triangles >= 40 {
                    for i in photos.indices where photos[i].depth == nil {
                        let photo = photos[i]
                        let nearby = mesh.compactMap { item -> (RoomMeshChunk, Float)? in
                            let vector = item.center - photo.position
                            let square = simd_length_squared(vector)
                            return square < 36 && simd_dot(vector, photo.forward) > -0.75 ? (item.chunk, square) : nil
                        }.sorted { $0.1 < $1.1 }.prefix(30)
                        if let depth = RoomDepthFusion.rasterDepth(photo: photo, chunks: nearby.map({ $0.0 })) {
                            photos[i] = photo.usingDepth(depth)
                        }
                    }
                }
                progress(0.16)
                var room = TexturedRoom()
                for (i, item) in mesh.enumerated() {
                    guard room.triangles < RoomTexturing.triangleLimit else { break }
                    RoomTexturing.append(item.chunk, photos: photos, to: &room)
                    if i % 5 == 0 { progress(0.16 + 0.74 * Double(i + 1) / Double(mesh.count)) }
                }
                if (room.triangles < 40 || room.texturedTriangles == 0), self.rawSurface.room.triangles >= 40 {
                    room = self.rawSurface.room
                }
                guard room.triangles >= 40 else { throw RoomScanError.noMesh }
                guard room.texturedTriangles > 0 else { throw RoomScanError.noColor }
                progress(0.94)
                let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                let url = documents.appendingPathComponent("Uy-rangli-" + UUID().uuidString.prefix(8) + ".glb")
                try RoomGLB.write(room, photos: photos, to: url, landmarks: landmarks)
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
