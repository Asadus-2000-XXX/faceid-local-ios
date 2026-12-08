import Foundation
import simd

struct RoomOutline: Sendable {
    enum Kind: String, Sendable {
        case wall, door, window, opening, cabinet, bed, sofa, television, table, chair

        var furniture: Bool {
            switch self {
            case .cabinet, .bed, .sofa, .television, .table, .chair: true
            default: false
            }
        }

        var label: String? {
            switch self {
            case .door: "Eshik"
            case .window: "Deraza"
            case .opening: "O‘tish joyi"
            case .cabinet: "Shkaf"
            case .bed: "Karavot"
            case .sofa: "Divan"
            case .television: "Televizor"
            case .table: "Stol"
            case .chair: "Stul"
            case .wall: nil
            }
        }
    }

    let identifier: UUID
    let kind: Kind
    let transform: simd_float4x4
    let dimensions: SIMD3<Float>

    var center: SIMD3<Float> {
        let p = transform.columns.3
        return SIMD3(p.x, p.y, p.z)
    }

    var portal: Bool { kind == .door || kind == .opening }

    private static let rectangle = [(0, 1), (1, 2), (2, 3), (3, 0)]
    private static let box = rectangle + [(4, 5), (5, 6), (6, 7), (7, 4), (0, 4), (1, 5), (2, 6), (3, 7)]

    var edges: [(Int, Int)] { kind.furniture ? Self.box : Self.rectangle }

    var corners: [SIMD3<Float>] {
        let x = dimensions.x / 2, y = dimensions.y / 2
        func face(_ z: Float) -> [SIMD3<Float>] {
            [point(-x, -y, z), point(x, -y, z), point(x, y, z), point(-x, y, z)]
        }
        guard kind.furniture else { return face(0) }
        let z = max(0.015, dimensions.z / 2)
        return face(-z) + face(z)
    }

    private func point(_ x: Float, _ y: Float, _ z: Float) -> SIMD3<Float> {
        let p = transform * SIMD4(x, y, z, 1)
        return SIMD3(p.x, p.y, p.z)
    }

    func sharesSurface(with other: Self) -> Bool {
        guard kind == other.kind || (portal && other.portal) else { return false }
        let a = transform.columns.2, b = other.transform.columns.2
        return simd_distance(center, other.center) < (kind == .wall ? 0.28 : 0.40)
            && abs(simd_dot(SIMD3(a.x, a.y, a.z), SIMD3(b.x, b.y, b.z))) > 0.94
            && abs(dimensions.x - other.dimensions.x) < 0.55
    }
}

struct RoomPassage {
    private struct Approach {
        let point: SIMD3<Float>
        let time: TimeInterval
    }

    private var sides = [UUID: Approach]()
    private var lastTransition = -Double.infinity

    mutating func resetApproaches() { sides.removeAll() }

    mutating func crossing(_ position: SIMD3<Float>, at time: TimeInterval, through outlines: [RoomOutline]) -> Bool {
        let portals = outlines.filter(\.portal)
        sides = sides.filter { time - $0.value.time < 6 }
        for portal in portals where simd_distance(portal.center, position) < 2.0 {
            let p = simd_inverse(portal.transform) * SIMD4(position, 1)
            guard p.z.isFinite, abs(p.z) >= 0.29, abs(p.z) <= 1.45,
                  abs(p.x) < portal.dimensions.x / 2 + 0.25, abs(p.y) < portal.dimensions.y / 2 + 0.20 else { continue }
            let next = SIMD3(p.x, p.y, p.z)
            let previous = sides.updateValue(Approach(point: next, time: time), forKey: portal.identifier)
            guard let previous, previous.point.z * p.z < 0, time - lastTransition > 4 else { continue }
            let weight = previous.point.z / (previous.point.z - p.z)
            let hit = previous.point + (next - previous.point) * weight
            if abs(hit.x) <= portal.dimensions.x / 2 + 0.07, abs(hit.y) <= portal.dimensions.y / 2 + 0.12 {
                lastTransition = time
                sides.removeAll()
                return true
            }
        }
        return false
    }
}
