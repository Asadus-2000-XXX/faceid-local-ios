import Foundation
import CoreGraphics

@main
enum MeshSmoke {
    static func main() throws {
        let w=240,h=280
        var depths=[Float]()
        for y in 0..<h {
            for x in 0..<w {
                let dx=Float(x-120)/72,dy=Float(y-144)/106
                let r=dx*dx+dy*dy
                depths.append(r>1.23 ? 1.80 : 0.56 + 0.040*r - 0.027*exp(-14*r))
            }
        }
        let depth=DepthMap(width:w,height:h,samples:depths,fx:220,fy:240,cx:120,cy:140)
        let box=CGRect(x:0.20,y:0.14,width:0.60,height:0.72)
        let nose=CGPoint(x:0.5,y:0.51)
        let measured=try GLBWriter.buildSurface(depth:depth,face:box,faceCenter:nose,dense:false)
        let dense=try GLBWriter.buildSurface(depth:depth,face:box,faceCenter:nose,dense:true)
        precondition(measured.triangles>1000 && dense.triangles>=1_000_000)
        precondition(dense.positions.allSatisfy(\.isFinite))
        precondition(dense.indices.allSatisfy { $0 < UInt32(dense.positions.count/3) })
        let output=URL(fileURLWithPath:CommandLine.arguments[1])
        let source=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[2]))
        try GLBWriter.export(dense,texture:source,dense:true,to:output)
        print("Measured \(measured.triangles) triangles, dense \(dense.triangles) triangles, synthetic fixture")
    }
}
