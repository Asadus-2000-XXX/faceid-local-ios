import Foundation
import CoreGraphics
import simd

@main
enum MeshSmoke {
    static func main() throws {
        let native=DepthMap(width:4,height:3,samples:Array(0..<12).map {Float($0)},fx:10,fy:13,cx:1,cy:0.75)
        let portrait=native.aligned(toWidth:3,height:4)
        precondition(portrait?.samples == [8,4,0,9,5,1,10,6,2,11,7,3])
        precondition(portrait?.fx==13 && portrait?.fy==10 && portrait?.cx==1.25 && portrait?.cy==1)
        var guide=PhotoGuide()
        precondition(guide.pick(yaw:0,pitch:0.42) == .front)
        guide.save(.front,yaw:0,pitch:0.42,feature:[])
        precondition(guide.pick(yaw:0.18,pitch:0.42) == .right)
        guide.save(.right,yaw:0.18,pitch:0.42,feature:[])
        precondition(guide.pick(yaw:0.18,pitch:0.42) == nil && guide.pick(yaw:-0.18,pitch:0.42) == .left)
        var shutter=SteadyPhoto()
        let face=CGRect(x:0.30,y:0.25,width:0.25,height:0.35)
        precondition(!shutter.observe(.front,bounds:face,at:0,manual:true))
        precondition(shutter.observe(.front,bounds:face,at:0.16,manual:true))
        let move=face.offsetBy(dx:0.2,dy:0)
        precondition(!shutter.observe(.front,bounds:move,at:0.2,manual:true))
        print("Depth rotation/intrinsics, pose uniqueness and steady shutter smoke passed")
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
        try verifyRoom(photo:URL(fileURLWithPath:CommandLine.arguments[2]),output:URL(fileURLWithPath:CommandLine.arguments[3]))
    }

    static func verifyRoom(photo:URL,output:URL) throws {
        func frame(distance:UInt16) -> RoomPhoto {
            let depth=RoomDepthGrid(width:8,height:8,millimeters:Array(repeating:distance,count:64))
            return RoomPhoto(jpeg:photo,position:.zero,forward:SIMD3(0,0,-1),view:matrix_identity_float4x4,
                             focal:SIMD2(0.75,0.75),principal:SIMD2(0.5,0.5),depth:depth)
        }
        let frames=[frame(distance:650), frame(distance:2000)]
        let points:[SIMD3<Float>]=[SIMD3(-0.3,-0.24,-2),SIMD3(0.3,-0.24,-2),SIMD3(0.24,0.25,-2),
                                  SIMD3(-0.2,-0.24,1),SIMD3(0.2,-0.24,1),SIMD3(0.2,0.25,1)]
        var room=TexturedRoom()
        RoomTexturing.append(RoomMeshChunk(vertices:points,indices:[0,1,2,3,4,5]),photos:frames,to:&room)
        precondition(room.triangles==2 && room.texturedTriangles==1)
        precondition(room.groups[0]==nil && room.groups[1]?.count==15 && room.groups[RoomTexturing.neutral]?.count==15)
        let colors=room.groups[1]!
        precondition(abs(colors[3] - 0.3875) < 0.0001 && abs(colors[4] - 0.59) < 0.0001)
        let door=RoomOutline(identifier:UUID(),kind:.door,transform:matrix_identity_float4x4,dimensions:SIMD3(0.9,2,0.1))
        let window=RoomOutline(identifier:UUID(),kind:.window,transform:matrix_identity_float4x4,dimensions:SIMD3(0.9,2,0.1))
        var passage=RoomPassage()
        precondition(!passage.crossing(SIMD3(0,0,-0.55),at:0,through:[window]))
        precondition(!passage.crossing(SIMD3(0,0,0.55),at:1,through:[window]))
        precondition(!passage.crossing(SIMD3(0.72,0,-0.5),at:2,through:[door]))
        precondition(!passage.crossing(SIMD3(0.72,0,0.5),at:3,through:[door]))
        precondition(!passage.crossing(SIMD3(0.1,0,-0.57),at:4,through:[door]))
        precondition(!passage.crossing(SIMD3(0.1,0,-0.06),at:5,through:[door]))
        precondition(passage.crossing(SIMD3(0.1,0,0.40),at:6,through:[door]))
        precondition(!passage.crossing(SIMD3(0.1,0,0.50),at:7,through:[door]))
        precondition(!passage.crossing(SIMD3(0.1,0,-0.50),at:8,through:[door]))
        try RoomGLB.write(room,photos:frames,to:output,landmarks:[door,window])
        print("Room RGB projection, depth occlusion, doorway crossing and texture smoke passed")
    }
}
