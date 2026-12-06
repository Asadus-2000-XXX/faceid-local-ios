import Foundation
import CoreGraphics

enum FaceIDError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let text) = self { return text }
        return nil
    }
}

struct DepthMap {
    let width: Int
    let height: Int
    let samples: [Float]
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float

    init(width: Int, height: Int, samples: [Float], fx: Float, fy: Float, cx: Float, cy: Float) {
        self.width=width;self.height=height;self.samples=samples
        self.fx=fx;self.fy=fy;self.cx=cx;self.cy=cy
    }

    func median(at p: CGPoint) -> Float? {
        guard p.x.isFinite,p.y.isFinite,p.x>=0,p.x<=1,p.y>=0,p.y<=1 else {return nil}
        let x=Int(p.x*CGFloat(width-1)), y=Int(p.y*CGFloat(height-1))
        var values=[Float]()
        for yy in max(0,y-2)...min(height-1,y+2) {
            for xx in max(0,x-2)...min(width-1,x+2) {
                let v=samples[yy*width+xx]
                if v.isFinite && v>0.12 && v<3.5 {values.append(v)}
            }
        }
        guard values.count>=5 else{return nil}
        values.sort();return values[values.count/2]
    }

    func faceShape(_ bounds: CGRect, points: [CGPoint]) -> DepthSignal {
        guard points.count>=5, let nose=median(at:points[2]) else {return .missing}
        let p=points[2]
        let dx=bounds.width*0.22
        let dy=bounds.height*0.055
        guard let a=median(at:CGPoint(x:p.x-dx,y:p.y+dy)),
              let b=median(at:CGPoint(x:p.x+dx,y:p.y+dy)) else {return .missing}
        let relief=(a+b)*0.5-nose
        if relief>=0.009 && relief<=0.085 && abs(a-b)<0.12 {return .curved}
        if abs(relief)<0.006 && abs(a-b)<0.05 {return .flat}
        return .missing
    }
}

enum DepthSignal: Equatable { case curved, flat, missing }
