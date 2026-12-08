import Foundation
import simd

struct RoomDepthGrid: Sendable {
    let width: Int
    let height: Int
    // Zero represents an uncertain or missing depth.
    let millimeters: [UInt16]

    func distance(at uv: SIMD2<Float>) -> Float? {
        guard uv.x >= 0, uv.y >= 0, uv.x < 1, uv.y < 1 else { return nil }
        let x = Int(uv.x * Float(width))
        let y = Int(uv.y * Float(height))
        let value = millimeters[y * width + x]
        return value == 0 ? nil : Float(value) / 1000
    }
}

struct RoomPhoto: Sendable {
    let jpeg: URL
    let position: SIMD3<Float>
    let forward: SIMD3<Float>
    let view: simd_float4x4
    let focal: SIMD2<Float>
    let principal: SIMD2<Float>
    let depth: RoomDepthGrid

    func projection(of point: SIMD3<Float>) -> SIMD3<Float> {
        let local = view * SIMD4(point, 1)
        let z = -local.z
        return SIMD3(principal.x + focal.x * local.x / z, principal.y - focal.y * local.y / z, z)
    }

    func visibility(at sample: SIMD3<Float>, edge: Float) -> Float? {
        guard sample.z.isFinite, sample.z > 0.22, sample.z < 5,
              sample.x > edge, sample.y > edge, sample.x < 1 - edge, sample.y < 1 - edge,
              let depth = depth.distance(at: SIMD2(sample.x, sample.y)) else { return nil }
        let error = abs(depth - sample.z)
        guard error <= 0.045 + sample.z * 0.035 else { return nil }
        return error
    }
}

struct RoomMeshChunk: Sendable {
    let vertices: [SIMD3<Float>]
    let indices: [UInt32]
}

struct TexturedRoom: Sendable {
    // The five floats per vertex are a world position and photographic UV.
    var groups = [Int: [Float]]()
    var triangles = 0
    var texturedTriangles = 0
}

enum RoomTexturing {
    static let neutral = -1
    static let triangleLimit = 1_200_000

    static func append(_ chunk: RoomMeshChunk, photos: [RoomPhoto], to room: inout TexturedRoom) {
        guard !chunk.vertices.isEmpty, room.triangles < triangleLimit else { return }
        let center = chunk.vertices.reduce(SIMD3<Float>.zero, +) / Float(chunk.vertices.count)
        let candidates = photos.indices.compactMap { id -> (Int, Float)? in
            let photo = photos[id]
            let displacement = center - photo.position
            let distance = simd_length(displacement)
            guard distance < 6, simd_dot(displacement, photo.forward) > -0.7 else { return nil }
            let p = photo.projection(of: center)
            let offset = abs(p.x - 0.5) + abs(p.y - 0.5)
            return (id, distance + (p.z <= 0 || !offset.isFinite ? 6 : min(offset, 2) * 2.4))
        }.sorted { $0.1 < $1.1 }.prefix(36)
        let projections = candidates.map { candidate in
            let id = candidate.0
            let photo = photos[id]
            let samples = chunk.vertices.map { photo.projection(of: $0) }
            return (id, samples)
        }
        for offset in stride(from: 0, to: chunk.indices.count - chunk.indices.count % 3, by: 3) {
            if room.triangles == triangleLimit { break }
            let i = Int(chunk.indices[offset])
            let j = Int(chunk.indices[offset + 1])
            let k = Int(chunk.indices[offset + 2])
            guard i < chunk.vertices.count, j < chunk.vertices.count, k < chunk.vertices.count else { continue }
            let a = chunk.vertices[i], b = chunk.vertices[j], c = chunk.vertices[k]
            let area = simd_cross(b - a, c - a)
            let length = simd_length(area)
            guard length.isFinite, length > 0.0000001 else { continue }
            let normal = area / length
            let midpoint = (a + b + c) / 3
            var bestID = neutral
            var bestScore: Float = 0
            var bestUV = [SIMD2<Float>]()
            for (id, samples) in projections {
                let photo = photos[id]
                let direction = photo.position - midpoint
                let distance = simd_length(direction)
                let incidence = abs(simd_dot(direction, normal)) / max(distance, 0.01)
                guard incidence > 0.24 else { continue }
                let p = samples[i], q = samples[j], r = samples[k]
                guard let errorP = photo.visibility(at: p, edge: 0.012),
                      let errorQ = photo.visibility(at: q, edge: 0.012),
                      let errorR = photo.visibility(at: r, edge: 0.012) else { continue }
                let mid = photo.projection(of: midpoint)
                guard let errorMid = photo.visibility(at: mid, edge: 0.015) else { continue }
                let centerWeight = 1 - 0.45 * (abs(mid.x - 0.5) + abs(mid.y - 0.5))
                let error = (errorP + errorQ + errorR + errorMid) / 4
                let score = incidence * centerWeight / (max(0.45, distance) * (1 + 12 * error))
                if score > bestScore {
                    bestScore = score
                    bestID = id
                    bestUV = [SIMD2(p.x, p.y), SIMD2(q.x, q.y), SIMD2(r.x, r.y)]
                }
            }
            let uv = bestID == neutral ? [SIMD2<Float>](repeating: .zero, count: 3) : bestUV
            append(a, uv[0], to: &room.groups[bestID, default: []])
            append(b, uv[1], to: &room.groups[bestID, default: []])
            append(c, uv[2], to: &room.groups[bestID, default: []])
            room.triangles += 1
            if bestID != neutral { room.texturedTriangles += 1 }
        }
    }

    private static func append(_ vertex: SIMD3<Float>, _ uv: SIMD2<Float>, to output: inout [Float]) {
        output.append(vertex.x)
        output.append(vertex.y)
        output.append(vertex.z)
        output.append(uv.x)
        output.append(uv.y)
    }
}
