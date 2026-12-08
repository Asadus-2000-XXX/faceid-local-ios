import ARKit
import RoomPlan
import simd

final class HouseLayoutDelegate: NSObject, RoomCaptureSessionDelegate {
    var update: (@Sendable ([RoomOutline]) -> Void)?
    var instruction: (@Sendable (String) -> Void)?
    var finished: (@Sendable () -> Void)?

    func captureSession(_ session: RoomCaptureSession, didUpdate room: CapturedRoom) {
        let walls = room.walls.map { Self.outline($0, kind: .wall) }
        let doors = room.doors.map { Self.outline($0, kind: .door) }
        let windows = room.windows.map { Self.outline($0, kind: .window) }
        let openings = room.openings.map { Self.outline($0, kind: .opening) }
            .filter { opening in !doors.contains { opening.sharesSurface(with: $0) } }
        let furniture = room.objects.compactMap(Self.furniture)
        update?(walls + doors + windows + openings + furniture)
    }

    private static func outline(_ surface: CapturedRoom.Surface, kind: RoomOutline.Kind) -> RoomOutline {
        RoomOutline(identifier: surface.identifier, kind: kind,
                    transform: surface.transform, dimensions: surface.dimensions)
    }

    private static func furniture(_ object: CapturedRoom.Object) -> RoomOutline? {
        let kind: RoomOutline.Kind
        switch object.category {
        case .storage: kind = .cabinet
        case .bed: kind = .bed
        case .sofa: kind = .sofa
        case .television: kind = .television
        case .table: kind = .table
        case .chair: kind = .chair
        default: return nil
        }
        return RoomOutline(identifier: object.identifier, kind: kind,
                           transform: object.transform, dimensions: object.dimensions)
    }

    func captureSession(_ session: RoomCaptureSession, didProvide prompt: RoomCaptureSession.Instruction) {
        let message: String
        switch prompt {
        case .moveCloseToWall: message = "Devor yoki eshikka yaqinroq yuring."
        case .moveAwayFromWall: message = "Atrofni qamrash uchun bir qadam ortga yuring."
        case .turnOnLight: message = "Rangli detallar uchun chiroqni yoqing."
        case .slowDown: message = "Kamerani sekinroq aylantiring."
        case .lowTexture: message = "Kamerani burchak, eshik yoki naqshli sirtga qarating."
        case .normal: message = ""
        @unknown default: message = ""
        }
        instruction?(message)
    }

    func captureSession(_ session: RoomCaptureSession, didEndWith data: CapturedRoomData, error: Error?) {
        finished?()
    }
}
