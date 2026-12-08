import Foundation
import CoreGraphics

enum PhotoPose: String {
    case front, left, right, up, down
    var label:String {
        switch self {
        case .front:return "Old"
        case .left:return "Chap"
        case .right:return "O‘ng"
        case .up:return "Tepa"
        case .down:return "Past"
        }
    }
}

struct PhotoGuide {
    private(set) var poses=[PhotoPose]()
    private(set) var front=[Float]()
    private var yaw0:Float=0
    private var pitch0:Float=0

    var instruction:String {
        switch poses.count {
        case 0:return "Yuzni oldinga to‘g‘rilang."
        case 1:return "Bir oz chapga yoki o‘ngga qarang."
        case 2:return "Endi boshqa yonga qarang."
        case 3:return "Boshni sal ko‘taring yoki sal tushiring."
        case 4:return "Qolgan vertikal rakursni ko‘rsating."
        default:return "Besh rakurs tayyor."
        }
    }

    func pick(yaw:Float,pitch:Float)->PhotoPose? {
        guard yaw.isFinite,pitch.isFinite else{return nil}
        let y=yaw-yaw0,p=pitch-pitch0
        switch poses.count {
        case 0: return abs(yaw)<0.28 && (0.13...0.77).contains(pitch) ? .front:nil
        case 1,2:
            guard abs(y)>=0.115,abs(y)<=0.76 else{return nil}
            let pose:PhotoPose=y<0 ? .left:.right
            return poses.contains(pose) ? nil:pose
        case 3,4:
            guard abs(y)<0.30,abs(p)>=0.043,abs(p)<0.33 else{return nil}
            let pose:PhotoPose=p<0 ? .up:.down
            return poses.contains(pose) ? nil:pose
        default:return nil
        }
    }
    mutating func save(_ pose:PhotoPose,yaw:Float,pitch:Float,feature:[Float]) {
        if poses.isEmpty {yaw0=yaw;pitch0=pitch;front=feature}
        poses.append(pose)
    }
}

struct SteadyPhoto {
    private var pose:PhotoPose?
    private var bounds:CGRect = .zero
    private var start:TimeInterval=0
    private var last:TimeInterval=0
    private var count=0

    mutating func reset() {pose=nil;count=0}
    mutating func observe(_ p:PhotoPose,bounds next:CGRect,at now:TimeInterval,manual:Bool)->Bool {
        let stationary=pose==p && now-last<0.5 && abs(next.midX-bounds.midX)<bounds.width*0.12 &&
            abs(next.midY-bounds.midY)<bounds.height*0.12 && abs(next.width-bounds.width)<bounds.width*0.17
        if !stationary {pose=p;bounds=next;start=now;count=0}
        last=now;count+=1
        return count>=2 && now-start >= (manual ? 0.14:0.50)
    }
}
