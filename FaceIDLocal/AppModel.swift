import Foundation
import UIKit
import Combine
import AVFoundation
import CoreImage

enum WorkPage: Equatable { case identify, enroll, scan }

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
    @Published private(set) var cameraRunning=false
    @Published private(set) var cameraFailure=false
    @Published private(set) var vaultReady=false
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
    private var homeCameraBeforeFaceScan:CameraMode?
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
        private var request:(mode:Bool,deadline:TimeInterval)?
        private var enrollment=PhotoGuide()
        var steady=SteadyPhoto()
        let gallery:[LocalPerson]
        init(purpose:WorkPage,generation:Int,gallery:[LocalPerson],guide:PhotoGuide?=nil) {
            self.purpose=purpose;self.generation=generation;self.gallery=gallery
            if let guide {enrollment=guide}
        }
        func arm(_ mode:Bool) {
            lock.lock();defer{lock.unlock()}
            request=(mode,ProcessInfo.processInfo.systemUptime+3.0)
        }
        func pending(_ now:TimeInterval)->Bool {
            lock.lock();defer{lock.unlock()}
            if let request,request.deadline<now {self.request=nil}
            return request != nil
        }
        func take()->Bool? {
            lock.lock();defer{lock.unlock()}
            let current=request;request=nil
            return current?.mode
        }
        func guide()->PhotoGuide {lock.lock();defer{lock.unlock()};return enrollment}
        func advance(_ pose:PhotoPose,yaw:Float,pitch:Float,front:[Float]) {
            lock.lock();defer{lock.unlock()}
            enrollment.save(pose,yaw:yaw,pitch:pitch,feature:front)
        }
    }

    init() {
        available=CameraMode.allCases.filter {$0.device() != nil}
        mode=available.contains(.regular) ? .regular : (available.first ?? .regular)
        let urls=["yunet","sface","pad"].compactMap {Bundle.main.url(forResource:$0,withExtension:"onnx")}
        jobs.async {
            do {
                guard urls.count==3,let vision=FIDVision(detector:urls[0].path,recognizer:urls[1].path,pad:urls[2].path) else {
                    throw FaceIDError.message("Yuz tanish modellari ochilmadi.")
                }
                let gallery=Result { () throws -> (LocalGallery,[LocalPerson]) in
                    let db=try LocalGallery()
                    return (db,try db.list())
                }
                let exports=Self.loadExports()
                DispatchQueue.main.async {
                    self.vision=vision;self.exports=exports;self.ready=true
                    switch gallery {
                    case .success((let db,let rows)):self.vault=db;self.people=rows;self.vaultReady=true;self.status=""
                    case .failure(let error):self.status=error.localizedDescription
                    }
                }
            } catch {DispatchQueue.main.async {self.status=error.localizedDescription}}
        }
    }

    private static func documents() throws -> URL {
        try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
    }

    private static func loadExports()->[ExportItem] {
        let types:Set<String>=["glb","usdz","json"]
        return (try? FileManager.default.contentsOfDirectory(at:documents(),includingPropertiesForKeys:nil))?
            .filter {types.contains($0.pathExtension.lowercased())}
            .map {ExportItem(url:$0,triangles:nil)} ?? []
    }

    func releaseCameraForRoom(_ completion:@escaping ()->Void) {
        generation+=1;task=nil;page=nil;cameraRunning=false
        capture.stop(completion:completion)
    }

    func refreshFiles(){exports=Self.loadExports()}

    func startFaceScan() {
        guard ready,!busy else{return}
        homeCameraBeforeFaceScan=mode
        if !mode.usesDepth {mode=available.contains(.front) ? .front:.lidar}
        start(.scan)
    }

    func changeCamera(_ selected:CameraMode) {
        guard selected != mode,available.contains(selected),!busy else{return}
        if page == .scan && !selected.usesDepth {return}
        if page == .enroll && poseIndex>0 {return}
        mode=selected
        if let page {start(page)}
    }

    func retryCamera() {
        guard let page else{return}
        start(page,resumeEnrollment:page == .enroll)
    }

    func start(_ purpose:WorkPage,resumeEnrollment:Bool=false) {
        guard ready,!busy,let vision else {return}
        if purpose == .enroll && !vaultReady {status="Profil bazasi ochilmagan.";return}
        if purpose == .scan && !mode.usesDepth {status="3D yuz uchun TrueDepth yoki LiDAR kerak.";return}
        let selectedMode=mode
        let guide=resumeEnrollment ? task?.guide():nil
        generation+=1
        let epoch=generation
        let work=WorkSession(purpose:purpose,generation:epoch,gallery:people,guide:guide)
        task=work
        marks=[];cameraInfo="";canTake=false;scanDepthValid=false;cameraRunning=false;cameraFailure=false
        if purpose == .scan {meshPreview=nil}
        page=purpose
        status="Kamera ochilmoqda…"
        if purpose == .enroll && !resumeEnrollment {shots=[];poseIndex=0}
        func launch() {
            self.capture.start(selectedMode,frames:{ [weak self] video,depth,now in
                self?.read(video,depth:depth,now:now,vision:vision,work:work)
            },ready:{ result in
                guard self.generation==epoch else {return}
                switch result {
                case .success: break
                case .failure(let error):
                    self.status=error.localizedDescription
                    self.cameraRunning=false;self.cameraFailure=true
                }
            })
        }
        switch AVCaptureDevice.authorizationStatus(for:.video) {
        case .authorized: launch()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for:.video){granted in DispatchQueue.main.async {
                guard self.generation==epoch else{return}
                if granted {launch()} else {
                    self.status="Sozlamalarda kamera ruxsatini bering.";self.cameraFailure=true
                }
            }}
        default: status="Sozlamalarda kamera ruxsatini bering.";cameraFailure=true
        }
    }

    func closeCamera() {
        generation+=1;task=nil;capture.stop()
        page=nil;marks=[];canTake=false;busy=false;cameraRunning=false;cameraFailure=false;status=""
        if let original=homeCameraBeforeFaceScan {
            mode=original
            homeCameraBeforeFaceScan=nil
        }
        speaker.stopSpeaking(at:.immediate)
    }

    func startEnrollment(name:String,consent:String) {
        registrationName=String(name.trimmingCharacters(in:.whitespacesAndNewlines).prefix(90))
        registrationConsent=String(consent.trimmingCharacters(in:.whitespacesAndNewlines).prefix(240))
        guard !registrationName.isEmpty,!registrationConsent.isEmpty else {return}
        start(.enroll)
    }

    var currentPose:String {task?.guide().instruction ?? "Yuzni kadrga kiriting"}

    func takePose() {
        guard let task,cameraRunning,poseIndex<5 else{return}
        status="Suratga olish kutilmoqda. Yuzni tiniq va barqaror tuting."
        task.arm(false)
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
        DispatchQueue.main.async {
            guard self.generation==work.generation else{return}
            if !self.cameraRunning {self.cameraRunning=true}
            if self.cameraFailure {self.cameraFailure=false}
            let size="\(w) × \(h)"
            if self.cameraInfo != size {self.cameraInfo=size}
        }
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
            enrollmentFrame(selected,totalFaces:faces.count,frame:image,work:work,ratio:ratio,now:now)
        case .scan:
            let usable=selected.flatMap { face -> (CGRect,CGPoint)? in
                let p=face.landmarks.map(\.cgPointValue)
                guard p.count==5,let map,let z=map.median(at:p[2]),z>=0.17,z<=1.45,
                    face.bounds.width>0.14,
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

    private func enrollmentFrame(_ face:FIDFace?,totalFaces:Int,frame:CVPixelBuffer,work:WorkSession,
                                 ratio:CGFloat,now:TimeInterval) {
        let guide=work.guide()
        guard guide.poses.count<5 else{return}
        var eligible=false
        var prompt=guide.instruction
        var shot:EnrollmentShot?
        let manual=work.pending(now)
        let draw=face.map {FaceMark(id:0,name:"",person:nil,box:$0.bounds,points:$0.landmarks.map(\.cgPointValue),reason:"")}
        if totalFaces>1 {
            work.steady.reset();prompt="Kadrda faqat bitta yuz qolsin."
        } else if let face {
            if face.bounds.width<0.18 {
                work.steady.reset();prompt="Yuzni kameraga yaqinroq olib keling."
            } else if let vec=FaceMatcher.vector(face) {
                if guide.poses.count>0 && FaceMatcher.dot(vec,guide.front)<0.40 {
                    work.steady.reset();prompt="Avvalgi yuz bilan moslik sust. Yuzni kamroq buring."
                } else if let pose=guide.pick(yaw:face.yaw,pitch:face.pitch) {
                    eligible=true
                    prompt="Rakurs mos. Yuzni bir lahza qimirlatmang."
                    if work.steady.observe(pose,bounds:face.bounds,at:now,manual:manual) {
                        if let photo=jpeg(frame) {
                            shot=EnrollmentShot(pose:pose.label,feature:vec,photo:photo)
                            work.advance(pose,yaw:face.yaw,pitch:face.pitch,front:vec)
                            _=work.take()
                        } else {
                            prompt="Kadrni kodlab bo‘lmadi. Qayta urinib ko‘ring."
                        }
                        work.steady.reset()
                    }
                } else {work.steady.reset()}
            } else {
                work.steady.reset();prompt="Yuzni bir tekis yoriting va fokusni kuting."
            }
        } else {
            work.steady.reset();prompt="Yuzni kadr ichiga keltiring."
        }
        let saved=shot
        let text=prompt
        let ready=eligible
        let next=work.guide()
        DispatchQueue.main.async {
            guard self.generation==work.generation else{return}
            self.aspect=ratio;self.marks=draw.map {[$0]} ?? []
            if let saved,self.shots.count==guide.poses.count {
                self.shots.append(saved);self.poseIndex=self.shots.count
                UIImpactFeedbackGenerator(style:.light).impactOccurred()
                self.status=self.poseIndex==5 ? "Besh rakurs tayyor. Profilni saqlang.":next.instruction
            } else {self.status=text}
            self.canTake=ready && self.poseIndex<5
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
