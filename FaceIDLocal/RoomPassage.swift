import Foundation
import simd

struct RoomOutline: Sendable {
    enum Kind: String, Sendable {
        case wall, door, window, opening, object

        var label: String? {
            switch self {
            case .door: "Eshik"
            case .window: "Deraza"
            case .opening: "O‘tish joyi"
            default: nil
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

    var corners: [SIMD3<Float>] {
        let x = dimensions.x / 2, y = dimensions.y / 2
        return [point(-x, -y), point(x, -y), point(x, y), point(-x, y)]
    }

    private func point(_ x: Float, _ y: Float) -> SIMD3<Float> {
        let p = transform * SIMD4(x, y, 0, 1)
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
