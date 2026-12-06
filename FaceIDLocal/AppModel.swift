import Foundation
import UIKit
import Combine
import AVFoundation
import CoreImage

enum WorkPage: Equatable { case identify, enroll, scan }
private let poses=["Old","Chap","O‘ng","Tepa","Past"]

final class AppModel: ObservableObject {
    @Published var page: WorkPage?
    @Published var status="Ilova tayyorlanmoqda…"
    @Published var cameraInfo=""
    @Published var people=[LocalPerson]()
    @Published var marks=[FaceMark]()
    @Published var aspect:CGFloat = 9/16
    @Published var canTake=false
    @Published var poseIndex=0
    @Published var available=[CameraMode]()
    @Published var mode:CameraMode = .regular
    @Published var ready=false
    @Published var busy=false
    @Published var exports=[ExportItem]()
    @Published var speak=true
    @Published var scanDepthValid=false
    @Published var meshPreview: SurfacePreviewPayload?
    let capture=DepthCapture()
    private let jobs=DispatchQueue(label:"FaceID.local-files",qos:.userInitiated)
    private var vault:LocalGallery?
    private var vision:FIDVision?
    private var task:WorkSession?
    private var generation=0
    private var shots=[EnrollmentShot]()
    private var registrationName=""
    private var registrationConsent=""
    private let speaker=AVSpeechSynthesizer()
    private var spoken=[UUID:TimeInterval]()
    private var saved=[UUID:TimeInterval]()
    private let ci=CIContext(options:[.cacheIntermediates:false])

    struct ExportItem:Identifiable {
        var id:URL {url}
        let url:URL
        let triangles:Int?
    }

    private final class WorkSession {
        let purpose:WorkPage
        let matcher=FaceMatcher()
        let generation:Int
        private let lock=NSLock()
        private var request:Bool?
        private var enrollment=(pose:0,yaw:Float(0),pitch:Float(0),front:[Float]())
        let gallery:[LocalPerson]
        init(purpose:WorkPage,generation:Int,gallery:[LocalPerson]) {
            self.purpose=purpose;self.generation=generation;self.gallery=gallery
        }
        func arm(_ mode:Bool) {lock.lock();request=mode;lock.unlock()}
        func pending()->Bool {lock.lock();defer {lock.unlock()};return request != nil}
        func take()->Bool? {lock.lock();defer {lock.unlock()};let x=request;request=nil;return x}
        func guide()->(pose:Int,yaw:Float,pitch:Float,front:[Float]) {
            lock.lock();defer{lock.unlock()};return enrollment
        }
        func advance(_ index:Int,yaw:Float,pitch:Float,front:[Float]) {
            lock.lock();defer {lock.unlock()}
            guard index==enrollment.pose else{return}
            if index==0 {enrollment=(index+1,yaw,pitch,front)}
            else {enrollment.pose+=1}
        }
    }

    init() {
        available=CameraMode.allCases.filter {$0.device() != nil}
        mode=available.contains(.front) ? .front:.regular
        let urls=["yunet","sface","pad"].compactMap {Bundle.main.url(forResource:$0,withExtension:"onnx")}
        jobs.async {
            do {
                guard urls.count==3,let vision=FIDVision(detector:urls[0].path,recognizer:urls[1].path,pad:urls[2].path) else {
                    throw FaceIDError.message("Yuz tanish modellari ochilmadi.")
                }
                let vault=try LocalGallery()
                let rows=try vault.list()
                let exports=(try? FileManager.default.contentsOfDirectory(at:Self.documents(),includingPropertiesForKeys:nil))
                    .map {$0.filter {$0.pathExtension.lowercased()=="glb"}.map {ExportItem(url:$0,triangles:nil)}} ?? []
                DispatchQueue.main.async {
                    self.vault=vault;self.vision=vision;self.people=rows;self.exports=exports
                    self.ready=true;self.status=""
                }
            } catch {DispatchQueue.main.async {self.status=error.localizedDescription}}
        }
    }

    private static func documents() throws -> URL {
        try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
    }

    func start(_ purpose:WorkPage) {
        guard ready,!busy,let vision else {return}
        if purpose == .scan && !mode.usesDepth {status="3D skan uchun TrueDepth yoki LiDAR kamerasini tanlang.";return}
        generation+=1
        let epoch=generation
        let work=WorkSession(purpose:purpose,generation:epoch,gallery:people)
        task=work
        marks=[];cameraInfo="";canTake=false;scanDepthValid=false
        if purpose == .scan {meshPreview=nil}
        page=purpose
        status="Kamera ochilmoqda…"
        if purpose == .enroll {shots=[];poseIndex=0}
        func launch() {
            self.capture.start(self.mode,frames:{ [weak self] video,depth,now in
                self?.read(video,depth:depth,now:now,vision:vision,work:work)
            },ready:{ result in
                guard self.generation==epoch else {return}
                switch result {
                case .success(let text): self.cameraInfo=text
                case .failure(let error): self.status=error.localizedDescription
                }
            })
        }
        switch AVCaptureDevice.authorizationStatus(for:.video) {
        case .authorized: launch()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for:.video){granted in DispatchQueue.main.async {
                guard self.generation==epoch else{return}
                if granted {launch()} else {self.status="Sozlamalarda kamera ruxsatini bering."}
            }}
        default: status="Sozlamalarda kamera ruxsatini bering."
        }
    }

    func closeCamera() {
        generation+=1;task=nil;capture.stop()
        page=nil;marks=[];canTake=false;busy=false;status="";speaker.stopSpeaking(at:.immediate)
    }

    func startEnrollment(name:String,consent:String) {
        registrationName=String(name.trimmingCharacters(in:.whitespacesAndNewlines).prefix(90))
        registrationConsent=String(consent.trimmingCharacters(in:.whitespacesAndNewlines).prefix(240))
        guard !registrationName.isEmpty,!registrationConsent.isEmpty else {return}
        start(.enroll)
    }

    var currentPose:String { poseIndex<5 ? poses[poseIndex]:"Beshta rakurs tayyor" }

    func takePose() {
        guard let task,canTake,poseIndex<5 else {return}
        canTake=false;task.arm(false)
    }

    func exportMesh(dense:Bool) {
        guard let task,scanDepthValid,!busy else{return}
        busy=true;status="Sensor kadri kutilmoqda…"
        task.arm(dense)
    }

    func saveEnrollment() {
        guard poseIndex==5,shots.count==5,!busy,let vault else{return}
        busy=true
        let samples=shots,name=registrationName,consent=registrationConsent
        jobs.async {
            do {
                let p=try vault.add(name:name,consent:consent,shots:samples)
                DispatchQueue.main.async {
                    self.closeCamera();self.people.insert(p,at:0);self.shots=[];self.status="Profil saqlandi."
                }
            } catch {DispatchQueue.main.async {self.busy=false;self.status=error.localizedDescription}}
        }
    }

    func delete(_ id: UUID) {
        guard let vault else{return}
        jobs.async {
            do {try vault.delete(id);DispatchQueue.main.async {self.people.removeAll {$0.id==id}}}
            catch {DispatchQueue.main.async {self.status=error.localizedDescription}}
        }
    }

    private func jpeg(_ pixels:CVPixelBuffer)->Data? {
        let input=CIImage(cvPixelBuffer:pixels)
        let maxSide=max(input.extent.width,input.extent.height)
        let scale=min(1,2560/max(1,maxSide))
        let image=input.transformed(by:CGAffineTransform(scaleX:scale,y:scale))
        guard let cg=ci.createCGImage(image,from:image.extent) else{return nil}
        return UIImage(cgImage:cg).jpegData(compressionQuality:0.93)
    }

    private func read(_ image:CVPixelBuffer,depth:AVDepthData?,now:TimeInterval,vision:FIDVision,work:WorkSession) {
        let w=CVPixelBufferGetWidth(image),h=CVPixelBufferGetHeight(image)
        let ratio=CGFloat(w)/CGFloat(max(1,h))
        let faces=vision.analyze(image)
        let map=(work.purpose == .enroll) ? nil : depth.flatMap {DepthMap($0,photoWidth:w,photoHeight:h)}
        let selected=faces.count==1 ? faces.first:nil
        switch work.purpose {
        case .identify:
            let hits=work.matcher.evaluate(faces,depth:map,gallery:work.gallery,now:now)
            DispatchQueue.main.async {
                guard self.generation==work.generation else{return}
                self.aspect=ratio;self.marks=hits
                if hits.isEmpty {self.status="Yuz kutilmoqda"}
                else {self.status=hits[0].reason}
                for hit in hits {if let id=hit.person {self.record(id,name:hit.name,now:now)}}
            }
        case .enroll:
            enrollmentFrame(selected,frame:image,work:work,ratio:ratio)
        case .scan:
            let usable=selected.flatMap { face -> (CGRect,CGPoint)? in
                let p=face.landmarks.map(\.cgPointValue)
                guard p.count==5,let map,let z=map.median(at:p[2]),z<=1.45,
                    face.bounds.width>0.16,face.liveness>=0.20,
                    map.faceShape(face.bounds,points:p) != .flat else {return nil}
                return(face.bounds,p[2])
            }
            let draw=selected.map { face in
                FaceMark(id:0,name:"",person:nil,box:face.bounds,points:face.landmarks.map(\.cgPointValue),reason:"")
            }
            let depthCorners=map != nil
            DispatchQueue.main.async {
                guard self.generation==work.generation else{return}
                self.aspect=ratio;self.marks=draw.map {[$0]} ?? [];self.scanDepthValid=usable != nil
                if !self.busy {
                    self.status=usable != nil ? "Chuqurlik tayyor. Yuzni bir lahza barqaror tuting." :
                        (depthCorners ? "Kadrda bitta yuz bo‘lsin. Yaqinroq keling." : "Sensor chuqurligi kutilmoqda…")
                }
            }
            if let request=work.take() {
                guard let usable,let map,let texture=jpeg(image) else {
                    DispatchQueue.main.async {
                        if self.generation==work.generation {self.busy=false;self.status="Barqaror yuz chuqurligi kelmadi. Qayta bosing."}
                    }
                    return
                }
                DispatchQueue.main.async {if self.generation==work.generation{self.status="GLB modeli tayyorlanmoqda…"}}
                jobs.async {
                    do {
                        let surface=try GLBWriter.buildSurface(depth:map,face:usable.0,faceCenter:usable.1,dense:request)
                        let preview:FaceSurface
                        if request {preview=try GLBWriter.buildSurface(depth:map,face:usable.0,faceCenter:usable.1,dense:false)}
                        else {preview=surface}
                        let location=try Self.documents().appendingPathComponent("FaceID-"+String(UUID().uuidString.prefix(8))+".glb")
                        try GLBWriter.export(surface,texture:texture,dense:request,to:location)
                        DispatchQueue.main.async {
                            self.exports.insert(ExportItem(url:location,triangles:surface.triangles),at:0)
                            if self.generation == work.generation {
                                self.busy=false;self.meshPreview=SurfacePreviewPayload(surface:preview,jpeg:texture)
                                self.status="GLB saqlandi."
                            }
                        }
                    } catch {DispatchQueue.main.async {
                        if self.generation==work.generation {self.busy=false;self.status=error.localizedDescription}
                    }}
                }
            }
        }
    }

    private func enrollmentFrame(_ face:FIDFace?,frame:CVPixelBuffer,work:WorkSession,ratio:CGFloat) {
        let step=work.guide()
        guard step.pose<5 else{return}
        let instructions=["Yuz to‘g‘ri tursin","Yuzni chapga buring","Yuzni o‘ngga buring","Yuzni sal ko‘taring","Yuzni sal tushiring"]
        var eligible=false,shot:EnrollmentShot?
        let marks=face.map {FaceMark(id:0,name:"",person:nil,box:$0.bounds,points:$0.landmarks.map(\.cgPointValue),reason:"")}
        if let face,let vec=FaceMatcher.vector(face),face.bounds.width>=0.24,face.liveness>=0.24 {
            let yaw=face.yaw-step.yaw,pitch=face.pitch-step.pitch
            switch step.pose {
            case 0: eligible=abs(yaw)<0.19 && (0.16...0.72).contains(face.pitch)
            case 1: eligible=yaw>0.14 && yaw<0.66
            case 2: eligible=yaw < -0.14 && yaw > -0.66
            case 3: eligible=pitch < -0.055 && abs(yaw)<0.24
            default: eligible=pitch>0.055 && abs(yaw)<0.24
            }
            if step.pose>0 && FaceMatcher.dot(vec,step.front)<0.40 {eligible=false}
            if eligible && work.pending(),let photo=jpeg(frame),work.take() != nil {
                shot=EnrollmentShot(pose:poses[step.pose],feature:vec,photo:photo)
                work.advance(step.pose,yaw:face.yaw,pitch:face.pitch,front:vec)
            }
        }
        let captured=shot
        let allowed=eligible && captured==nil
        DispatchQueue.main.async {
            guard self.generation==work.generation else{return}
            self.aspect=ratio;self.marks=marks.map {[$0]} ?? []
            if let captured,self.shots.count==step.pose {
                self.shots.append(captured);self.poseIndex=self.shots.count
                self.status=self.poseIndex<5 ? instructions[self.poseIndex]:"Beshta rakurs tayyor."
            } else {
                self.status=allowed ? "Rakurs mos. Suratga olishni bosing." : instructions[step.pose]
            }
            self.canTake=allowed && self.poseIndex<5
        }
    }

    private func record(_ id:UUID,name:String,now:TimeInterval) {
        if speak && now-(spoken[id] ?? -100)<12 { /* leave the prior utterance alone */ }
        else if speak {
            spoken[id]=now
            let utterance=AVSpeechUtterance(string:name)
            utterance.rate=0.48
            let voices=AVSpeechSynthesisVoice.speechVoices()
            utterance.voice=voices.first {$0.language.hasPrefix("uz") || $0.language.hasPrefix("tr")} ??
                AVSpeechSynthesisVoice(language:"en-US")
            speaker.speak(utterance)
        }
        guard now-(saved[id] ?? -100)>=2.0,let i=people.firstIndex(where:{$0.id==id}),let vault else{return}
        saved[id]=now;people[i].lastSeen=Date()
        let p=people[i]
        jobs.async {try? vault.saveLastSeen(p)}
    }
}
