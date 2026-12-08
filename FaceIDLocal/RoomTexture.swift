import Foundation
import simd

struct RoomDepthGrid: Sendable {
    let width: Int
    let height: Int
    // Zero represents an uncertain or missing depth.
    let millimeters: [UInt16]

    func distance(at uv: SIMD2<Float>) -> Float? {
        guard width > 0, height > 0, uv.x >= 0, uv.y >= 0, uv.x < 1, uv.y < 1 else { return nil }
        let x = min(width - 1, Int(uv.x * Float(width)))
        let y = min(height - 1, Int(uv.y * Float(height)))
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
    let depth: RoomDepthGrid?

    func usingDepth(_ newDepth: RoomDepthGrid) -> Self {
        Self(jpeg: jpeg, position: position, forward: forward, view: view, focal: focal,
             principal: principal, depth: newDepth)
    }

    func projection(of point: SIMD3<Float>) -> SIMD3<Float> {
        let local = view * SIMD4(point, 1)
        let z = -local.z
        return SIMD3(principal.x + focal.x * local.x / z, principal.y - focal.y * local.y / z, z)
    }

    func visibility(at sample: SIMD3<Float>, edge: Float) -> Float? {
        guard sample.z.isFinite, sample.z > 0.22, sample.z < 5,
              sample.x > edge, sample.y > edge, sample.x < 1 - edge, sample.y < 1 - edge,
              let depth = depth?.distance(at: SIMD2(sample.x, sample.y)) else { return nil }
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

    static func append(_ chunk: RoomMeshChunk, photos: [RoomPhoto], to room: inout TexturedRoom,
                       candidateLimit: Int = 44, hideCeilingAbove: Float? = nil) {
        guard !chunk.vertices.isEmpty, room.triangles < triangleLimit else { return }
        let center = chunk.vertices.reduce(SIMD3<Float>.zero, +) / Float(chunk.vertices.count)
        let candidates = photos.indices.compactMap { id -> (Int, Float)? in
            let photo = photos[id]
            let displacement = center - photo.position
            let distance = simd_length(displacement)
            guard photo.depth != nil, distance < 6, simd_dot(displacement, photo.forward) > -0.7 else { return nil }
            let p = photo.projection(of: center)
            let offset = abs(p.x - 0.5) + abs(p.y - 0.5)
            return (id, distance + (p.z <= 0 || !offset.isFinite ? 6 : min(offset, 2) * 2.4))
        }.sorted { $0.1 < $1.1 }.prefix(candidateLimit)
        let projections = candidates.map { candidate in
            let id = candidate.0
            let photo = photos[id]
            let samples = chunk.vertices.map { photo.projection(of: $0) }
            return (id, samples)
        }
        var previousPhoto = [Int](repeating: neutral, count: chunk.vertices.count)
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
            if let height = hideCeilingAbove, midpoint.y > height, abs(normal.y) > 0.87 { continue }
            var bestID = neutral
            var bestScore: Float = 0
            var bestUV = (SIMD2<Float>.zero, SIMD2<Float>.zero, SIMD2<Float>.zero)
            for (id, samples) in projections {
                let photo = photos[id]
                let direction = photo.position - midpoint
                let distance = simd_length(direction)
                let incidence = abs(simd_dot(direction, normal)) / max(distance, 0.01)
                guard incidence > 0.24 else { continue }
                let p = samples[i], q = samples[j], r = samples[k]
                let mid = photo.projection(of: midpoint)
                guard let errorMid = photo.visibility(at: mid, edge: 0.015),
                      let errP = cornerError(p, photo: photo),
                      let errQ = cornerError(q, photo: photo),
                      let errR = cornerError(r, photo: photo) else { continue }
                let uncertain = Int(errP < 0 ? 1 : 0) + (errQ < 0 ? 1 : 0) + (errR < 0 ? 1 : 0)
                guard uncertain <= 1 else { continue }
                let centerWeight = 1 - 0.45 * (abs(mid.x - 0.5) + abs(mid.y - 0.5))
                let error = (max(errP, 0) + max(errQ, 0) + max(errR, 0) + errorMid) / Float(4 - uncertain)
                let neighbors = Int(previousPhoto[i] == id ? 1 : 0) + (previousPhoto[j] == id ? 1 : 0) + (previousPhoto[k] == id ? 1 : 0)
                let coherence = 1 + Float(neighbors) * 0.08
                let confidence: Float = uncertain == 0 ? 1 : 0.71
                let score = incidence * centerWeight * coherence * confidence / (max(0.40, distance) * (1 + 12 * error))
                if score > bestScore {
                    bestScore = score
                    bestID = id
                    bestUV = (SIMD2(p.x, p.y), SIMD2(q.x, q.y), SIMD2(r.x, r.y))
                }
            }
            append(a, bestUV.0, to: &room.groups[bestID, default: []])
            append(b, bestUV.1, to: &room.groups[bestID, default: []])
            append(c, bestUV.2, to: &room.groups[bestID, default: []])
            room.triangles += 1
            if bestID != neutral {
                room.texturedTriangles += 1
                previousPhoto[i] = bestID
                previousPhoto[j] = bestID
                previousPhoto[k] = bestID
            }
        }
    }

    // Permit one missing depth sample at an edge, while rejecting known mismatches and occluders.
    private static func cornerError(_ sample: SIMD3<Float>, photo: RoomPhoto) -> Float? {
        guard sample.z > 0.22, sample.z < 5, sample.x > 0.012, sample.x < 0.988,
              sample.y > 0.012, sample.y < 0.988 else { return nil }
        guard let depth = photo.depth?.distance(at: SIMD2(sample.x, sample.y)) else { return -1 }
        let error = abs(depth - sample.z)
        return error <= 0.055 + sample.z * 0.039 ? error : nil
    }

    private static func append(_ vertex: SIMD3<Float>, _ uv: SIMD2<Float>, to output: inout [Float]) {
        output.append(vertex.x)
        output.append(vertex.y)
        output.append(vertex.z)
        output.append(uv.x)
        output.append(uv.y)
    }
}
