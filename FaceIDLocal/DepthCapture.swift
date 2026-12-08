import AVFoundation
import UIKit

enum CameraMode: String, CaseIterable, Identifiable {
    case regular, frontRGB, front, lidar

    var id: Self { self }
    var title: String {
        switch self {
        case .regular: return "Asosiy orqa kamera"
        case .frontRGB: return "Old kamera"
        case .front: return "Old kamera · TrueDepth"
        case .lidar: return "Orqa kamera · LiDAR"
        }
    }
    var usesDepth: Bool { self == .front || self == .lidar }
    func device() -> AVCaptureDevice? {
        switch self {
        case .regular: return AVCaptureDevice.default(.builtInWideAngleCamera,for:.video,position:.back)
        case .frontRGB: return AVCaptureDevice.default(.builtInWideAngleCamera,for:.video,position:.front)
        case .front: return AVCaptureDevice.default(.builtInTrueDepthCamera,for:.video,position:.front)
        case .lidar: return AVCaptureDevice.default(.builtInLiDARDepthCamera,for:.video,position:.back)
        }
    }
}

extension DepthMap {
    init?(_ raw:AVDepthData,photoWidth:Int,photoHeight:Int) {
        let depth=raw.depthDataType == kCVPixelFormatType_DepthFloat32
            ? raw : raw.converting(toDepthDataType:kCVPixelFormatType_DepthFloat32)
        let map=depth.depthDataMap
        guard let calibration=depth.cameraCalibrationData else {return nil}
        let w=CVPixelBufferGetWidth(map),h=CVPixelBufferGetHeight(map)
        let ref=calibration.intrinsicMatrixReferenceDimensions
        guard ref.width>0,ref.height>0,w>1,h>1,
              CVPixelBufferLockBaseAddress(map,.readOnly)==kCVReturnSuccess else {return nil}
        defer {CVPixelBufferUnlockBaseAddress(map,.readOnly)}
        guard let address=CVPixelBufferGetBaseAddress(map) else {return nil}
        let m=calibration.intrinsicMatrix
        let sx=Float(w)/Float(ref.width),sy=Float(h)/Float(ref.height)
        let fx=abs(m.columns.0.x*sx),fy=abs(m.columns.1.y*sy)
        let cx=m.columns.2.x*sx,cy=m.columns.2.y*sy
        guard fx.isFinite,fy.isFinite,fx>=1,fy>=1,cx.isFinite,cy.isFinite else {return nil}
        var values=[Float]();values.reserveCapacity(w*h)
        for y in 0..<h {
            let row=address.advanced(by:y*CVPixelBufferGetBytesPerRow(map)).assumingMemoryBound(to:Float.self)
            values.append(contentsOf:UnsafeBufferPointer(start:row,count:w))
        }
        let native=DepthMap(width:w,height:h,samples:values,fx:fx,fy:fy,cx:cx,cy:cy)
        guard let aligned=native.aligned(toWidth:photoWidth,height:photoHeight) else {return nil}
        self=aligned
    }
}

final class DepthCapture:NSObject,AVCaptureVideoDataOutputSampleBufferDelegate,AVCaptureDataOutputSynchronizerDelegate {
    let session=AVCaptureSession()
    private let queue=DispatchQueue(label:"FaceID.camera",qos:.userInitiated)
    private let work=DispatchQueue(label:"FaceID.vision",qos:.userInitiated)
    private let availableFrame=DispatchSemaphore(value:1)
    private var sync:AVCaptureDataOutputSynchronizer?
    private var video:AVCaptureVideoDataOutput?
    private var depth:AVCaptureDepthDataOutput?
    private var callback:((CVPixelBuffer,AVDepthData?,TimeInterval)->Void)?
    private var lastFrame:TimeInterval=0
    private var epoch=0

    func start(_ mode:CameraMode,frames:@escaping(CVPixelBuffer,AVDepthData?,TimeInterval)->Void,
               ready:@escaping(Result<String,Error>)->Void) {
        queue.async {
            self.epoch+=1
            let token=self.epoch
            do {
                try self.configure(mode)
                self.callback=frames;self.lastFrame=0
                self.session.startRunning()
                guard self.session.isRunning else {throw FaceIDError.message("Kamera ishga tushmadi.")}
                DispatchQueue.main.async {ready(.success(mode.title))}
                self.queue.asyncAfter(deadline:.now()+4) {
                    if self.epoch==token,self.callback != nil,self.lastFrame==0 {
                        DispatchQueue.main.async {
                            ready(.failure(FaceIDError.message("Kameradan tasvir kelmadi. Qayta urinib ko‘ring yoki kamera manbasini almashtiring.")))
                        }
                    }
                }
            } catch {
                self.shutdown()
                DispatchQueue.main.async {ready(.failure(error))}
            }
        }
    }

    func stop(completion:(()->Void)?=nil) {
        queue.async {
            self.epoch+=1
            self.shutdown()
            if let completion {DispatchQueue.main.async(execute:completion)}
        }
    }

    private func shutdown() {
        callback=nil;sync?.setDelegate(nil,queue:nil);video?.setSampleBufferDelegate(nil,queue:nil)
        if session.isRunning {session.stopRunning()}
    }

    private func configure(_ mode:CameraMode) throws {
        guard let cam=mode.device() else {throw FaceIDError.message("Bu kamera ushbu iPhone’da mavjud emas.")}
        shutdown()
        sync=nil;video=nil;depth=nil
        session.beginConfiguration();defer {session.commitConfiguration()}
        for out in session.outputs {session.removeOutput(out)}
        for input in session.inputs {session.removeInput(input)}
        let input=try AVCaptureDeviceInput(device:cam)
        guard session.canAddInput(input) else {throw FaceIDError.message("Kamera kirishi ochilmadi.")}
        session.addInput(input)

        if mode.usesDepth {
            let valid:Set<OSType>=[kCVPixelFormatType_DepthFloat16,kCVPixelFormatType_DepthFloat32,
                                   kCVPixelFormatType_DisparityFloat16,kCVPixelFormatType_DisparityFloat32]
            struct Choice {
                let video:AVCaptureDevice.Format
                let depth:AVCaptureDevice.Format
                let score:Int
            }
            func size(_ f:AVCaptureDevice.Format)->CMVideoDimensions {
                CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            }
            func aspect(_ s:CMVideoDimensions)->Double { Double(max(s.width,s.height))/Double(max(1,min(s.width,s.height))) }
            var choices=[Choice]()
            for f in cam.formats {
                let rgb=size(f)
                let width=max(rgb.width,rgb.height)
                // Keep both streams at usable frame rates. Prefer the best supported sensor depth.
                guard width>=640,width<=3840,min(rgb.width,rgb.height)>=360 else {continue}
                for d in f.supportedDepthDataFormats where valid.contains(CMFormatDescriptionGetMediaSubType(d.formatDescription)) {
                    let dep=size(d)
                    let matching=abs(aspect(rgb)-aspect(dep)) < 0.12
                    let pixelScore=Int(dep.width)*Int(dep.height)*14
                    let rgbScore=width<=2304 ? Int(rgb.width)*Int(rgb.height) : 0
                    let exactDepth=CMFormatDescriptionGetMediaSubType(d.formatDescription)==kCVPixelFormatType_DepthFloat16 ||
                                   CMFormatDescriptionGetMediaSubType(d.formatDescription)==kCVPixelFormatType_DepthFloat32
                    let score=(matching ? 28_000_000 : 0)+pixelScore+rgbScore+(exactDepth ? 100_000 : 0)
                    choices.append(Choice(video:f,depth:d,score:score))
                }
            }
            guard let choice=choices.max(by:{$0.score<$1.score}),session.canSetSessionPreset(.inputPriority) else {
                throw FaceIDError.message("Tanlangan sensor chuqurlik oqimini taqdim etmadi.")
            }
            session.sessionPreset = .inputPriority
            try cam.lockForConfiguration()
            cam.activeFormat=choice.video
            cam.activeDepthDataFormat=choice.depth
            if cam.isFocusModeSupported(.continuousAutoFocus) {cam.focusMode = .continuousAutoFocus}
            if cam.isExposureModeSupported(.continuousAutoExposure) {cam.exposureMode = .continuousAutoExposure}
            cam.unlockForConfiguration()
        } else {
            // The normal camera remains a 1080p capture source, keeping the buffer and focus pipeline reliable.
            if session.canSetSessionPreset(.hd1920x1080) {session.sessionPreset = .hd1920x1080}
            else if session.canSetSessionPreset(.high) {session.sessionPreset = .high}
            try cam.lockForConfiguration()
            if cam.isFocusModeSupported(.continuousAutoFocus) {cam.focusMode = .continuousAutoFocus}
            if cam.isExposureModeSupported(.continuousAutoExposure) {cam.exposureMode = .continuousAutoExposure}
            cam.unlockForConfiguration()
        }

        let image=AVCaptureVideoDataOutput()
        image.alwaysDiscardsLateVideoFrames=true
        guard session.canAddOutput(image) else {throw FaceIDError.message("Video chiqishi ochilmadi.")}
        session.addOutput(image);video=image
        let preferred:[OSType]=[kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,kCVPixelFormatType_32BGRA]
        if let f=preferred.first(where:{image.availableVideoPixelFormatTypes.contains($0)}) {
            image.videoSettings=[kCVPixelBufferPixelFormatTypeKey as String:f]
        }
        if let c=image.connection(with:.video) {
            if c.isVideoRotationAngleSupported(90) {c.videoRotationAngle=90}
            if c.isVideoMirroringSupported {c.automaticallyAdjustsVideoMirroring=false;c.isVideoMirrored=false}
        }
        if mode.usesDepth {
            let range=AVCaptureDepthDataOutput();range.isFilteringEnabled=true
            range.alwaysDiscardsLateDepthData=true
            guard session.canAddOutput(range) else {throw FaceIDError.message("Chuqurlik chiqishi ochilmadi.")}
            session.addOutput(range)
            depth=range
            // Native sensor orientation stays attached to the calibration matrix and is transformed with the samples.
            let pair=AVCaptureDataOutputSynchronizer(dataOutputs:[image,range])
            pair.setDelegate(self,queue:queue);sync=pair
        } else {
            image.setSampleBufferDelegate(self,queue:queue)
        }
    }

    private func submit(_ sample:CMSampleBuffer,_ depth:AVDepthData?) {
        let now=ProcessInfo.processInfo.systemUptime
        guard now-lastFrame>=0.085,let callback,let pixel=CMSampleBufferGetImageBuffer(sample),
              availableFrame.wait(timeout:.now()) == .success else {return}
        lastFrame=now
        work.async {
            defer {self.availableFrame.signal()}
            callback(pixel,depth,now)
        }
    }
    func captureOutput(_ output:AVCaptureOutput,didOutput sampleBuffer:CMSampleBuffer,from connection:AVCaptureConnection) {
        guard output===video else{return}
        submit(sampleBuffer,nil)
    }
    func dataOutputSynchronizer(_ synchronizer:AVCaptureDataOutputSynchronizer,
                                didOutput collection:AVCaptureSynchronizedDataCollection) {
        guard synchronizer===sync,let video,let depth,
            let sample=collection.synchronizedData(for:video) as? AVCaptureSynchronizedSampleBufferData,
            !sample.sampleBufferWasDropped else{return}
        let pair=collection.synchronizedData(for:depth) as? AVCaptureSynchronizedDepthData
        submit(sample.sampleBuffer,pair?.depthDataWasDropped==false ? pair?.depthData:nil)
    }
}
