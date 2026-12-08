import Foundation
import simd

enum RoomDepthFusion {
    // A nearest-surface depth grid, rendered from real AR mesh triangles in the photo's coordinates.
    static func rasterDepth(photo: RoomPhoto, chunks: [RoomMeshChunk]) -> RoomDepthGrid? {
        let width = 160, height = 120
        let screen = SIMD2(Float(width), Float(height))
        var map = [UInt16](repeating: 0, count: width * height)
        func cross(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float { a.x * b.y - a.y * b.x }
        for chunk in chunks {
            let points = chunk.vertices.map { photo.projection(of: $0) }
            for i in stride(from: 0, to: chunk.indices.count - chunk.indices.count % 3, by: 3) {
                let ia = Int(chunk.indices[i]), ib = Int(chunk.indices[i + 1]), ic = Int(chunk.indices[i + 2])
                guard ia < points.count, ib < points.count, ic < points.count else { continue }
                let a = points[ia], b = points[ib], c = points[ic]
                guard (0.20...6).contains(a.z), (0.20...6).contains(b.z), (0.20...6).contains(c.z) else { continue }
                let p = SIMD2(a.x, a.y) * screen, q = SIMD2(b.x, b.y) * screen, r = SIMD2(c.x, c.y) * screen
                let lo = simd_max(simd_min(p, simd_min(q, r)), .zero)
                let hi = simd_min(simd_max(p, simd_max(q, r)), screen - 1)
                guard lo.x.isFinite, lo.y.isFinite, hi.x.isFinite, hi.y.isFinite,
                      lo.x <= hi.x, lo.y <= hi.y else { continue }
                let area = cross(q - p, r - p)
                guard area.isFinite, abs(area) > 0.0001 else { continue }
                for y in Int(lo.y)...Int(hi.y) {
                    for x in Int(lo.x)...Int(hi.x) {
                        let ray = SIMD2(Float(x) + 0.5, Float(y) + 0.5) - p
                        let wb = cross(ray, r - p) / area, wc = cross(q - p, ray) / area
                        let wa = 1 - wb - wc
                        guard min(wa, min(wb, wc)) >= -0.025 else { continue }
                        let inverse = wa / a.z + wb / b.z + wc / c.z
                        guard inverse > 1 / 6.2, inverse < 6 else { continue }
                        let depth = UInt16((1000 / inverse).rounded())
                        let index = y * width + x
                        if map[index] == 0 || depth < map[index] { map[index] = depth }
                    }
                }
            }
        }
        return map.contains(where: { $0 != 0 }) ? RoomDepthGrid(width: width, height: height, millimeters: map) : nil
    }

    struct MeasuredSurface {
        private struct Cell: Hashable {
            let x: Int
            let y: Int
            let z: Int
            let axis: Int
        }

        private struct Sample {
            let point: SIMD3<Float>
            let uv: SIMD2<Float>
            let z: Float
        }

        private var occupied = Set<Cell>()
        private(set) var room = TexturedRoom()
        let limit: Int

        init(limit: Int = RoomTexturing.triangleLimit) { self.limit = limit }

        mutating func add(photo: RoomPhoto, id: Int) -> TexturedRoom? {
            guard let grid = photo.depth, grid.width >= 2, grid.height >= 2, room.triangles < limit else { return nil }
            let world = simd_inverse(photo.view)
            let width = min(92, grid.width), height = min(70, grid.height)
            let points: [Sample?] = (0..<(width * height)).map { index in
                let uv = SIMD2((Float(index % width) + 0.5) / Float(width),
                               (Float(index / width) + 0.5) / Float(height))
                guard let z = grid.distance(at: uv) else { return nil }
                let x = (uv.x - photo.principal.x) * z / photo.focal.x
                let y = (photo.principal.y - uv.y) * z / photo.focal.y
                let point = world * SIMD4(x, y, -z, 1)
                guard point.x.isFinite, point.y.isFinite, point.z.isFinite else { return nil }
                return Sample(point: SIMD3(point.x, point.y, point.z), uv: uv, z: z)
            }
            var frameCells = Set<Cell>()
            var data = [Float]()
            func addTriangle(_ i: Int, _ j: Int, _ k: Int) {
                guard room.triangles + data.count / 15 < limit,
                      let a = points[i], let b = points[j], let c = points[k] else { return }
                let near = min(a.z, min(b.z, c.z)), far = max(a.z, max(b.z, c.z))
                guard far - near < 0.036 + near * 0.025 else { return }
                let cross = simd_cross(b.point - a.point, c.point - a.point)
                let n = SIMD3(abs(cross.x), abs(cross.y), abs(cross.z))
                guard simd_length_squared(n) > 1e-12 else { return }
                let center = (a.point + b.point + c.point) / 3
                let axis = n.x > n.y ? (n.x > n.z ? 0 : 2) : (n.y > n.z ? 1 : 2)
                let location = Cell(x: Int(floor(center.x / 0.04)), y: Int(floor(center.y / 0.04)),
                                    z: Int(floor(center.z / 0.04)), axis: axis)
                guard !occupied.contains(location) else { return }
                frameCells.insert(location)
                for sample in [a, b, c] {
                    data.append(sample.point.x)
                    data.append(sample.point.y)
                    data.append(sample.point.z)
                    data.append(sample.uv.x)
                    data.append(sample.uv.y)
                }
            }
            for y in 1..<height {
                for x in 1..<width {
                    let bottom = y * width + x, top = bottom - width
                    addTriangle(top - 1, bottom - 1, top)
                    addTriangle(top, bottom - 1, bottom)
                }
            }
            guard !data.isEmpty else { return nil }
            let count = data.count / 15
            occupied.formUnion(frameCells)
            room.groups[id] = data
            room.triangles += count
            room.texturedTriangles += count
            return TexturedRoom(groups: [id: data], triangles: count, texturedTriangles: count)
        }
    }
}
