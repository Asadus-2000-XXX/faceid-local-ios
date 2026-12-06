import AVFoundation
import UIKit
import simd

enum CameraMode: String, CaseIterable, Identifiable {
    case front, lidar, regular
    var id: Self { self }
    var title: String {
        switch self {
        case .front: return "Old kamera · TrueDepth"
        case .lidar: return "Orqa kamera · LiDAR"
        case .regular: return "Orqa kamera"
        }
    }
    var usesDepth: Bool { self != .regular }
    func device() -> AVCaptureDevice? {
        switch self {
        case .front: return AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
        case .lidar: return AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back)
        case .regular: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        }
    }
}

extension DepthMap {
    init?(_ raw: AVDepthData, photoWidth: Int, photoHeight: Int) {
        var depth=raw
        func portrait(_ pixels: CVPixelBuffer) -> Bool { CVPixelBufferGetHeight(pixels) >= CVPixelBufferGetWidth(pixels) }
        if portrait(depth.depthDataMap) != (photoHeight >= photoWidth) {
            depth=depth.applyingExifOrientation(photoHeight >= photoWidth ? .right : .left)
        }
        depth=depth.converting(toDepthDataType:kCVPixelFormatType_DepthFloat32)
        let map=depth.depthDataMap
        guard let calibration=depth.cameraCalibrationData else {return nil}
        let w=CVPixelBufferGetWidth(map), h=CVPixelBufferGetHeight(map)
        let ref=calibration.intrinsicMatrixReferenceDimensions
        guard ref.width>0, ref.height>0, w>1, h>1,
              abs(Double(w)/Double(h)-Double(photoWidth)/Double(photoHeight))<0.12,
              CVPixelBufferLockBaseAddress(map,.readOnly)==kCVReturnSuccess else {return nil}
        defer {CVPixelBufferUnlockBaseAddress(map,.readOnly)}
        guard let address=CVPixelBufferGetBaseAddress(map) else {return nil}
        let m=calibration.intrinsicMatrix
        let sx=Float(w)/Float(ref.width), sy=Float(h)/Float(ref.height)
        let fx=abs(m.columns.0.x*sx), fy=abs(m.columns.1.y*sy)
        let cx=m.columns.2.x*sx, cy=m.columns.2.y*sy
        guard fx.isFinite, fy.isFinite, fx>=1, fy>=1, cx.isFinite, cy.isFinite,
            cx>=0,cx<=Float(w),cy>=0,cy<=Float(h) else {return nil}
        var values=[Float]();values.reserveCapacity(w*h)
        for row in 0..<h {
            let base=address.advanced(by:row*CVPixelBufferGetBytesPerRow(map)).assumingMemoryBound(to:Float.self)
            values.append(contentsOf:UnsafeBufferPointer(start:base,count:w))
        }
        self.init(width:w,height:h,samples:values,fx:fx,fy:fy,cx:cx,cy:cy)
    }

}

final class DepthCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureDataOutputSynchronizerDelegate {
    let session=AVCaptureSession()
    private let queue=DispatchQueue(label:"FaceID.camera",qos:.userInitiated)
    private let work=DispatchQueue(label:"FaceID.vision",qos:.userInitiated)
    private let availableFrame=DispatchSemaphore(value:1)
    private var sync: AVCaptureDataOutputSynchronizer?
    private var video: AVCaptureVideoDataOutput?
    private var depth: AVCaptureDepthDataOutput?
    private var callback: ((CVPixelBuffer, AVDepthData?, TimeInterval)->Void)?
    private var lastFrame: TimeInterval = 0

    func start(_ mode: CameraMode, frames: @escaping(CVPixelBuffer,AVDepthData?,TimeInterval)->Void,
               ready: @escaping(Result<String,Error>)->Void) {
        queue.async {
            do {
                try self.configure(mode)
                self.callback=frames
                self.lastFrame=0
                self.session.startRunning()
                guard self.session.isRunning else {throw FaceIDError.message("Kamera ishga tushmadi.")}
                let input=self.session.inputs.first as? AVCaptureDeviceInput
                let dimensions=input.map { CMVideoFormatDescriptionGetDimensions($0.device.activeFormat.formatDescription) }
                let info=dimensions.map {"\($0.width) × \($0.height)"} ?? "Kamera tayyor"
                DispatchQueue.main.async {ready(.success(info))}
            } catch {
                if self.session.isRunning {self.session.stopRunning()}
                DispatchQueue.main.async {ready(.failure(error))}
            }
        }
    }

    func stop() { queue.async {
        self.callback=nil
        self.sync?.setDelegate(nil,queue:nil)
        self.video?.setSampleBufferDelegate(nil,queue:nil)
        if self.session.isRunning {self.session.stopRunning()}
    } }

    private func configure(_ mode:CameraMode) throws {
        guard let cam=mode.device() else {throw FaceIDError.message("Bu iPhone tanlangan sensorni taqdim etmadi.")}
        if session.isRunning {session.stopRunning()}
        sync?.setDelegate(nil,queue:nil);video?.setSampleBufferDelegate(nil,queue:nil)
        sync=nil;video=nil;depth=nil;callback=nil
        session.beginConfiguration()
        defer {session.commitConfiguration()}
        for out in session.outputs {session.removeOutput(out)}
        for input in session.inputs {session.removeInput(input)}
        let input=try AVCaptureDeviceInput(device:cam)
        guard session.canAddInput(input) else {throw FaceIDError.message("Kamera kirishi ochilmadi.")}
        session.addInput(input)
        let image=AVCaptureVideoDataOutput()
        image.alwaysDiscardsLateVideoFrames=true
        image.videoSettings=[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA]
        guard session.canAddOutput(image) else {throw FaceIDError.message("Video chiqishi ochilmadi.")}
        session.addOutput(image);video=image

        if mode.usesDepth {
            let choices=cam.formats.flatMap { format in
                format.supportedDepthDataFormats.filter {
                    let subtype=CMFormatDescriptionGetMediaSubType($0.formatDescription)
                    return subtype==kCVPixelFormatType_DepthFloat16 || subtype==kCVPixelFormatType_DepthFloat32
                }.map { (format,$0) }
            }.filter { (color,range) in
                let size=CMVideoFormatDescriptionGetDimensions(color.formatDescription)
                let dep=CMVideoFormatDescriptionGetDimensions(range.formatDescription)
                let rgbAspect=Double(max(size.width,size.height))/Double(max(1,min(size.width,size.height)))
                let depthAspect=Double(max(dep.width,dep.height))/Double(max(1,min(dep.width,dep.height)))
                return max(size.width,size.height)<=4096 && min(size.width,size.height)>=480 &&
                    abs(rgbAspect-depthAspect)<0.11
            }
            func area(_ format:AVCaptureDevice.Format)->Int {
                let d=CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                return Int(d.width)*Int(d.height)
            }
            guard let choice=choices.max(by:{ l,r in
                let left=area(l.1),right=area(r.1)
                return left==right ? area(l.0)<area(r.0) : left<right
            }) else {throw FaceIDError.message("Ushbu sensorda chuqurlik oqimi ochilmadi.")}
            session.sessionPreset = .inputPriority
            try cam.lockForConfiguration()
            cam.activeFormat=choice.0;cam.activeDepthDataFormat=choice.1
            if cam.isFocusModeSupported(.continuousAutoFocus) {cam.focusMode = .continuousAutoFocus}
            cam.unlockForConfiguration()
            let range=AVCaptureDepthDataOutput();range.isFilteringEnabled=true
            range.alwaysDiscardsLateDepthData=true
            guard session.canAddOutput(range) else {throw FaceIDError.message("Chuqurlik chiqishi ochilmadi.")}
            session.addOutput(range);depth=range
            orient(range.connection(with:.depthData))
            let pair=AVCaptureDataOutputSynchronizer(dataOutputs:[image,range])
            pair.setDelegate(self,queue:queue);sync=pair
        } else {
            if session.canSetSessionPreset(.hd4K3840x2160) {session.sessionPreset = .hd4K3840x2160}
            else if session.canSetSessionPreset(.hd1920x1080) {session.sessionPreset = .hd1920x1080}
            else {session.sessionPreset = .high}
            image.setSampleBufferDelegate(self,queue:queue)
        }
        orient(image.connection(with:.video))
    }

    private func orient(_ connection:AVCaptureConnection?) {
        guard let connection else {return}
        if connection.isVideoOrientationSupported {connection.videoOrientation = .portrait}
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring=false
            connection.isVideoMirrored=false
        }
    }

    private func submit(_ sample:CMSampleBuffer,_ depth:AVDepthData?) {
        let now=ProcessInfo.processInfo.systemUptime
        guard now-lastFrame>=0.085,let callback,let pixel=CMSampleBufferGetImageBuffer(sample),
              availableFrame.wait(timeout:.now()) == .success else {return}
        lastFrame=now
        work.async {
            defer { self.availableFrame.signal() }
            callback(pixel,depth,now)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard output === video else {return}
        submit(sampleBuffer,nil)
    }

    func dataOutputSynchronizer(_ synchronizer:AVCaptureDataOutputSynchronizer,
                                didOutput collection:AVCaptureSynchronizedDataCollection) {
        guard synchronizer===sync,let video,let depth,
            let sample=collection.synchronizedData(for:video) as? AVCaptureSynchronizedSampleBufferData,
            !sample.sampleBufferWasDropped else {return}
        let pair=collection.synchronizedData(for:depth) as? AVCaptureSynchronizedDepthData
        submit(sample.sampleBuffer,pair?.depthDataWasDropped==false ? pair?.depthData : nil)
    }
}
