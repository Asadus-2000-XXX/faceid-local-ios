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

    func aligned(toWidth colorWidth:Int,height colorHeight:Int)->DepthMap? {
        guard width>1,height>1,colorWidth>0,colorHeight>0,samples.count==width*height else{return nil}
        let rotate=(height>width) != (colorHeight>colorWidth)
        let ow=rotate ? height:width
        let oh=rotate ? width:height
        let target=Double(colorWidth)/Double(colorHeight)
        let actual=Double(ow)/Double(oh)
        // Small aspect differences come from the centered video crop of the depth field of view.
        guard min(target/actual,actual/target)>0.72 else{return nil}
        let cropW=actual>target ? Int((Double(oh)*target).rounded()).clamped(to:2...ow):ow
        let cropH=actual<target ? Int((Double(ow)/target).rounded()).clamped(to:2...oh):oh
        let left=(ow-cropW)/2,top=(oh-cropH)/2
        if !rotate && cropW==width && cropH==height {return self}
        var out=[Float]();out.reserveCapacity(cropW*cropH)
        for y in top..<top+cropH {
            for x in left..<left+cropW {
                out.append(rotate ? samples[(height-1-x)*width+y] : samples[y*width+x])
            }
        }
        let centerX=rotate ? Float(height-1)-cy:cx
        let centerY=rotate ? cx:cy
        return DepthMap(width:cropW,height:cropH,samples:out,fx:rotate ? fy:fx,fy:rotate ? fx:fy,
                        cx:centerX-Float(left),cy:centerY-Float(top))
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

private extension Int {
    func clamped(to range:ClosedRange<Int>)->Int {Swift.min(range.upperBound,Swift.max(range.lowerBound,self))}
}
