import Foundation
import CoreGraphics

struct FaceSurface {
    var positions: [Float]
    var texcoords: [Float]
    var indices: [UInt32]
    var triangles: Int { indices.count/3 }
}

enum GLBWriter {
    private struct Grid {
        let photoBox: CGRect
        let left: Int
        let top: Int
        let width: Int
        let height: Int
        let med: Float
    }

    static func buildSurface(depth: DepthMap, face: CGRect, faceCenter: CGPoint, dense: Bool) throws -> FaceSurface {
        guard let median=depth.median(at:faceCenter),median < 1.5 else {
            throw FaceIDError.message("Yuzga yaqinroq keling. Markazdagi chuqurlik yetarli emas.")
        }
        let frame=CGRect(x:0,y:0,width:1,height:1)
        let r=face.insetBy(dx:-face.width*0.05,dy:-face.height*0.10).intersection(frame)
        guard !r.isEmpty else {throw FaceIDError.message("Yuz kadrda yo‘q.")}
        let left=max(0,Int(r.minX*CGFloat(depth.width-1)))
        let top=max(0,Int(r.minY*CGFloat(depth.height-1)))
        let right=min(depth.width-1,Int(ceil(r.maxX*CGFloat(depth.width-1))))
        let bottom=min(depth.height-1,Int(ceil(r.maxY*CGFloat(depth.height-1))))
        let g=Grid(photoBox:r,left:left,top:top,width:right-left+1,height:bottom-top+1,med:median)
        guard g.width>=18,g.height>=18 else {throw FaceIDError.message("Yuz kadrda mayda. Kameraga yaqinroq keling.")}
        let low=triangulate(depth:depth,grid:g,scale:1)
        guard low.triangles>=180 else {throw FaceIDError.message("Yuz chuqurligi yetarli emas. Yorug‘likni tekshirib qayta oling.")}
        if !dense || low.triangles>=1_000_000 {return low}

        // Higher density interpolates measured neighboring depths, so it adds polygons rather than sensor detail.
        let limit=min(1800.0/Double(max(g.width,g.height)),sqrt(1_450_000.0/Double(g.width*g.height)))
        var factor=min(limit, sqrt(1_060_000.0/Double(low.triangles)))
        var high=triangulate(depth:depth,grid:g,scale:factor)
        if high.triangles<1_000_000 && factor<limit {
            factor=min(limit,factor*1.05*sqrt(1_000_000.0/Double(max(1,high.triangles))))
            high=triangulate(depth:depth,grid:g,scale:factor)
        }
        guard high.triangles>=1_000_000 else {
            throw FaceIDError.message("Bu skanda 1 mln uchburchak uchun haqiqiy yuz qismi yetarli emas. Oddiy GLB rejimini yoki yangi skanni tanlang.")
        }
        return high
    }

    private static func triangulate(depth d: DepthMap, grid g: Grid, scale: Double) -> FaceSurface {
        let w=max(2,Int((Double(g.width-1)*scale).rounded(.up))+1)
        let h=max(2,Int((Double(g.height-1)*scale).rounded(.up))+1)
        let xStep=Float(g.width-1)/Float(w-1),yStep=Float(g.height-1)/Float(h-1)
        var vertices=[Float]();vertices.reserveCapacity(w*h*3/4*3)
        var uv=[Float]();uv.reserveCapacity(w*h*3/4*2)
        var inds=[UInt32]();inds.reserveCapacity((w-1)*(h-1)*4)
        let bad=UInt32.max
        var prior=[UInt32](repeating:bad,count:w)
        var next=prior
        let box=g.photoBox
        let centerU=Float(box.midX), centerV=Float(box.midY)
        let rx=max(0.0001,Float(box.width)*0.51),ry=max(0.0001,Float(box.height)*0.53)
        func index(_ u: Int,_ v: Int) -> Float {d.samples[v*d.width+u]}
        func triangle(_ a:UInt32,_ b:UInt32,_ c:UInt32) {
            guard a != bad,b != bad,c != bad else {return}
            let z0=vertices[Int(a)*3+2],z1=vertices[Int(b)*3+2],z2=vertices[Int(c)*3+2]
            if max(z0,max(z1,z2))-min(z0,min(z1,z2))<=0.045/Float(scale) + 0.003 {
                inds.append(a);inds.append(b);inds.append(c)
            }
        }
        for row in 0..<h {
            let y=min(Float(d.height-1),Float(g.top)+Float(row)*yStep)
            let y0=Int(y),y1=min(y0+1,d.height-1),t=y-Float(y0)
            for col in 0..<w {
                next[col]=bad
                let x=min(Float(d.width-1),Float(g.left)+Float(col)*xStep)
                let u=x/Float(d.width-1),v=y/Float(d.height-1)
                let a=(u-centerU)/rx,b=(v-centerV)/ry
                guard a*a+b*b<=1 else {continue}
                let x0=Int(x),x1=min(x0+1,d.width-1),s=x-Float(x0)
                let z0=index(x0,y0)
                let z:Float
                if scale<=1.001 {z=z0}
                else {
                    let z1=index(x1,y0),z2=index(x0,y1),z3=index(x1,y1)
                    let high=max(z0,max(z1,max(z2,z3))),low=min(z0,min(z1,min(z2,z3)))
                    guard z0.isFinite,z1.isFinite,z2.isFinite,z3.isFinite,
                          low>0.12,high-low<0.050 else {continue}
                    z=(z0*(1-s)+z1*s)*(1-t)+(z2*(1-s)+z3*s)*t
                }
                guard z.isFinite,z>0.12,abs(z-g.med)<0.15 else {continue}
                next[col]=UInt32(vertices.count/3)
                vertices.append((x-d.cx)*z/d.fx)
                vertices.append((d.cy-y)*z/d.fy)
                vertices.append(g.med-z)
                uv.append(u);uv.append(v)
            }
            if row>0 {
                for c in 1..<w {
                    triangle(prior[c-1],next[c-1],prior[c])
                    triangle(prior[c],next[c-1],next[c])
                }
            }
            swap(&prior,&next)
        }
        return FaceSurface(positions:vertices,texcoords:uv,indices:inds)
    }

    static func export(_ surface: FaceSurface, texture: Data, dense: Bool, to file: URL) throws {
        let count=surface.positions.count/3
        guard count>0,surface.indices.count>=3,surface.texcoords.count==count*2,!texture.isEmpty else {
            throw FaceIDError.message("GLB uchun yuz yoki tekstura yo‘q.")
        }
        var mins=[Float](repeating:.infinity,count:3),maxs=[Float](repeating:-.infinity,count:3)
        for (i,value) in surface.positions.enumerated() {
            mins[i%3]=min(mins[i%3],value);maxs[i%3]=max(maxs[i%3],value)
        }
        let lengths=[surface.positions.count*4,surface.texcoords.count*4,surface.indices.count*4,texture.count]
        var views=[[String:Any]](),end=0
        for (i,length) in lengths.enumerated() {
            var view:[String:Any]=["buffer":0,"byteOffset":end,"byteLength":length]
            if i<3 {view["target"]=i==2 ? 34963:34962}
            views.append(view);end+=((length+3)/4)*4
        }
        let gltf: [String:Any] = [
            "asset":["version":"2.0","generator":"FaceID Local",
                     "extras":["scan":"visible RGB-D surface","interpolated":dense,"triangles":surface.triangles]],
            "extensionsUsed":["KHR_materials_unlit"],"scene":0,"scenes":[["nodes":[0]]],"nodes":[["mesh":0]],
            "meshes":[["primitives":[["attributes":["POSITION":0,"TEXCOORD_0":1],"indices":2,"material":0,"mode":4]]]],
            "materials":[["doubleSided":true,"pbrMetallicRoughness":["baseColorTexture":["index":0],"metallicFactor":0],
                          "extensions":["KHR_materials_unlit":[String:Any]()]]],
            "textures":[["source":0,"sampler":0]],"samplers":[["wrapS":33071,"wrapT":33071]],
            "images":[["bufferView":3,"mimeType":"image/jpeg"]],"buffers":[["byteLength":end]],"bufferViews":views,
            "accessors":[
                ["bufferView":0,"componentType":5126,"count":count,"type":"VEC3","min":mins,"max":maxs],
                ["bufferView":1,"componentType":5126,"count":count,"type":"VEC2"],
                ["bufferView":2,"componentType":5125,"count":surface.indices.count,"type":"SCALAR"]
            ]
        ]
        var json=try JSONSerialization.data(withJSONObject:gltf,options:[.sortedKeys])
        while json.count%4 != 0 {json.append(32)}
        let size=12+8+json.count+8+end
        var output=Data();output.reserveCapacity(size)
        func uint(_ value:UInt32) {
            var v=value.littleEndian
            withUnsafeBytes(of:&v) {output.append(contentsOf:$0)}
        }
        uint(0x46546C67);uint(2);uint(UInt32(size));uint(UInt32(json.count));uint(0x4E4F534A);output.append(json)
        uint(UInt32(end));uint(0x004E4942)
        surface.positions.withUnsafeBytes {output.append(contentsOf:$0)}
        surface.texcoords.withUnsafeBytes {output.append(contentsOf:$0)}
        surface.indices.withUnsafeBytes {output.append(contentsOf:$0)}
        output.append(texture)
        while output.count%4 != 0 {output.append(0)}
        try output.write(to:file,options:[.atomic,.completeFileProtectionUnlessOpen])
    }
}
