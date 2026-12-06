import SwiftUI
import SceneKit
import UIKit

struct SurfacePreviewPayload {
    let surface: FaceSurface
    let jpeg: Data
}

struct SurfacePreview: View {
    let payload: SurfacePreviewPayload
    @Environment(\.dismiss) private var dismiss
    @State private var rendered: SCNScene?

    var body: some View {
        NavigationStack {
            Group {
                if let rendered {
                    SceneView(scene:rendered,options:[.allowsCameraControl,.autoenablesDefaultLighting])
                } else {
                    ProgressView("Yuz sirti tayyorlanmoqda")
                }
            }.background(Color.black)
              .navigationTitle("3D yuz modeli")
              .navigationBarTitleDisplayMode(.inline)
              .toolbar {ToolbarItem(placement:.topBarTrailing){Button("Yopish"){dismiss()}}}
              .task {if rendered==nil {rendered=makeScene()}}
        }
    }

    private func makeScene() -> SCNScene {
        let asset=payload.surface
        var vectors=[SCNVector3]();var uv=[CGPoint]()
        vectors.reserveCapacity(asset.positions.count/3)
        uv.reserveCapacity(asset.texcoords.count/2)
        var maximum:Float=0
        for k in stride(from:0,to:asset.positions.count,by:3) {
            let x=asset.positions[k],y=asset.positions[k+1],z=asset.positions[k+2]
            maximum=max(maximum,max(abs(x),max(abs(y),abs(z))))
            vectors.append(SCNVector3(x,y,z))
        }
        for k in stride(from:0,to:asset.texcoords.count,by:2) {
            uv.append(CGPoint(x:CGFloat(asset.texcoords[k]),y:CGFloat(1-asset.texcoords[k+1])))
        }
        let points=SCNGeometrySource(vertices:vectors)
        let texture=SCNGeometrySource(textureCoordinates:uv)
        let indices=asset.indices.withUnsafeBytes {Data($0)}
        let faces=SCNGeometryElement(data:indices,primitiveType:.triangles,primitiveCount:asset.triangles,bytesPerIndex:4)
        let geometry=SCNGeometry(sources:[points,texture],elements:[faces])
        let material=SCNMaterial()
        material.lightingModel = .constant
        material.diffuse.contents=UIImage(data:payload.jpeg)
        material.isDoubleSided=true
        geometry.materials=[material]
        let scene=SCNScene()
        scene.background.contents=UIColor(white:0.045,alpha:1)
        scene.rootNode.addChildNode(SCNNode(geometry:geometry))
        let camera=SCNNode()
        camera.camera=SCNCamera()
        camera.camera?.zNear=0.01
        camera.position=SCNVector3(0,0,max(0.18,maximum*3.4))
        scene.rootNode.addChildNode(camera)
        return scene
    }
}
