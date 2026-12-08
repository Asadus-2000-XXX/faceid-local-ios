import SwiftUI
import RoomPlan
import ARKit
import AVFoundation
import QuickLook

@MainActor
final class HouseScanController:NSObject,ObservableObject,RoomCaptureViewDelegate {
    enum Phase:Equatable {case idle,scanning,processing,exporting}
    let arSession=ARSession()
    weak var roomView:RoomCaptureView?
    @Published private(set) var phase:Phase = .idle
    @Published private(set) var rooms=[CapturedRoom]()
    @Published var status="Birinchi xonani boshlang. Devor va burchaklarni sekin ko‘rsating."
    @Published var preview:URL?
    @Published private(set) var files=[URL]()
    private var active=true
    private var finishPrompt=false
    private var generation=0

    override init() {super.init()}
    // RoomCaptureViewDelegate inherits NSCoding. Room scans are written explicitly to the Files output.
    required init?(coder:NSCoder) {super.init()}
    nonisolated func encode(with coder:NSCoder) {}

    static var supported:Bool {RoomCaptureSession.isSupported}

    func startRoom() {
        guard active,phase == .idle,let view=roomView else{return}
        guard Self.supported else {status="Uy skani uchun LiDAR’li iPhone kerak.";return}
        let begin={ [weak self,weak view] in
            guard let self,let view,self.active,self.phase == .idle else{return}
            self.generation+=1
            self.phase = .scanning
            self.status="Devor, pol va eshiklar bo‘ylab sekin harakat qiling."
            view.captureSession.run(configuration:RoomCaptureSession.Configuration())
        }
        switch AVCaptureDevice.authorizationStatus(for:.video) {
        case .authorized:begin()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for:.video) {granted in
                Task { @MainActor in
                    if granted {begin()} else {self.status="Kamera ruxsatini Sozlamalarda yoqing."}
                }
            }
        default:status="Kamera ruxsatini Sozlamalarda yoqing."
        }
    }

    func finishRoom() {
        guard active,phase == .scanning,let view=roomView else{return}
        phase = .processing
        status="Xona ishlanmoqda…"
        view.captureSession.stop(pauseARSession:false)
        let token=generation
        Task { @MainActor in
            try? await Task.sleep(for:.seconds(18))
            if self.active,self.generation==token,self.phase == .processing {
                self.status="Xona natijasi kutilmoqda. Kamerani ochiq qoldiring."
            }
        }
    }

    nonisolated func captureView(shouldPresent roomDataForProcessing:CapturedRoomData,error:Error?)->Bool {
        if let error {
            Task { @MainActor in
                guard self.active else{return}
                self.phase = .idle
                self.status="Xonani yakunlab bo‘lmadi. "+error.localizedDescription
            }
            return false
        }
        return true
    }

    nonisolated func captureView(didPresent processedResult:CapturedRoom,error:Error?) {
        Task { @MainActor in
            guard self.active,self.phase == .processing else{return}
            self.phase = .idle
            if let error {self.status="Xona saqlanmadi. "+error.localizedDescription;return}
            guard !processedResult.walls.isEmpty else {
                self.status="Devor aniqlanmadi. Shu xonani yana sekin skan qiling."
                return
            }
            self.rooms.append(processedResult)
            self.status="\(self.rooms.count) ta xona olindi. Keyingi xonaga piyoda o‘ting yoki uyni saqlang."
        }
    }

    func exportHouse() {
        guard active,phase == .idle,!rooms.isEmpty else{return}
        phase = .exporting
        let captures=rooms
        status="Xonalar birlashtirilmoqda…"
        Task {
            do {
                let root=try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
                let id="Uy-"+UUID().uuidString.prefix(8)
                let model=root.appendingPathComponent(id+".usdz")
                let json=root.appendingPathComponent(id+".json")
                let draft=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
                try FileManager.default.createDirectory(at:draft,withIntermediateDirectories:true)
                defer {try? FileManager.default.removeItem(at:draft)}
                let stagedModel=draft.appendingPathComponent("scan.usdz")
                let stagedJSON=draft.appendingPathComponent("scan.json")
                let metadata:Data
                if captures.count==1,let only=captures.first {
                    try only.export(to:stagedModel,exportOptions:.parametric)
                    metadata=try JSONEncoder().encode(only)
                } else {
                    let result=try await StructureBuilder(options:[.beautifyObjects]).capturedStructure(from:captures)
                    try result.export(to:stagedModel,metadataURL:nil,modelProvider:nil,exportOptions:.parametric)
                    metadata=try JSONEncoder().encode(result)
                }
                try metadata.write(to:stagedJSON,options:[.atomic])
                try FileManager.default.moveItem(at:stagedModel,to:model)
                do {try FileManager.default.moveItem(at:stagedJSON,to:json)}
                catch {try? FileManager.default.removeItem(at:model);throw error}
                guard active else{return}
                files=[model,json]
                status="Uy modeli saqlandi. Uni ko‘rish yoki fayl sifatida yuborish mumkin."
                phase = .idle
                finishPrompt=true
                arSession.pause()
            } catch {
                guard active else{return}
                phase = .idle
                status="Uy modelini saqlab bo‘lmadi. "+error.localizedDescription
            }
        }
    }

    var hasExport:Bool {finishPrompt}

    func close() {
        active=false
        if phase == .scanning {roomView?.captureSession.stop(pauseARSession:true)}
        arSession.pause()
    }
}

private struct RoomCamera:UIViewRepresentable {
    let controller:HouseScanController
    func makeUIView(context:Context)->RoomCaptureView {
        let view=RoomCaptureView(frame:.zero,arSession:controller.arSession)
        view.delegate=controller
        controller.roomView=view
        return view
    }
    func updateUIView(_ uiView:RoomCaptureView,context:Context) {}
}

struct HouseScanView:View {
    @StateObject private var controller=HouseScanController()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var confirmExit=false
    let filesChanged:()->Void

    var body:some View {
        VStack(spacing:0) {
            HStack {
                Button {
                    if controller.rooms.isEmpty || controller.hasExport {exit()}
                    else {confirmExit=true}
                } label:{Image(systemName:"chevron.left").frame(width:48,height:48)}
                .accessibilityLabel("Orqaga").disabled(controller.phase == .exporting)
                Text("Uy skani").font(.headline)
                Spacer()
                Text("\(controller.rooms.count) xona").font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary).padding(.trailing,18)
            }
            if HouseScanController.supported && !controller.hasExport {
                RoomCamera(controller:controller)
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                    .background(.black)
                    .accessibilityLabel("LiDAR xona ko‘rinishi")
            } else {
                VStack(spacing:14) {
                    Image(systemName:"cube.transparent").font(.system(size:56)).foregroundStyle(.tint)
                    Text(controller.hasExport ? "Uy modeli tayyor":"LiDAR mavjud emas").font(.title2.weight(.semibold))
                    if let usd=controller.files.first {
                        Button("3D modelni ko‘rish") {controller.preview=usd}
                            .buttonStyle(.borderedProminent).controlSize(.large)
                    }
                }
                .frame(maxWidth:.infinity,maxHeight:.infinity)
            }
            VStack(alignment:.leading,spacing:11) {
                Text(HouseScanController.supported ? controller.status:"Bu funksiya mos LiDAR’li iPhone’da ishlaydi.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if HouseScanController.supported && !controller.hasExport {
                    switch controller.phase {
                    case .idle:
                        HStack {
                            Button(controller.rooms.isEmpty ? "Xonani boshlash":"Keyingi xona"){
                                controller.startRoom()
                            }.buttonStyle(.borderedProminent).controlSize(.large)
                            Button("Uyni saqlash"){controller.exportHouse()}
                                .buttonStyle(.bordered).controlSize(.large).disabled(controller.rooms.isEmpty)
                        }
                    case .scanning:
                        Button("Xonani yakunlash"){controller.finishRoom()}
                            .buttonStyle(.borderedProminent).controlSize(.large)
                    case .processing,.exporting:
                        ProgressView()
                    }
                } else if !controller.files.isEmpty {
                    ShareLink(items:controller.files) {Label("USDZ va JSON yuborish",systemImage:"square.and.arrow.up")}
                        .buttonStyle(.bordered).controlSize(.large)
                }
            }.padding(16).frame(maxWidth:.infinity,alignment:.leading)
        }
        .background(.background)
        .quickLookPreview($controller.preview)
        .confirmationDialog("Uy skanidan chiqish",isPresented:$confirmExit) {
            Button("Skan seansini tugatish",role:.destructive){exit()}
            Button("Davom etish",role:.cancel){}
        } message: {Text("Chiqsangiz, shu seansdagi saqlanmagan skanlar bekor bo‘ladi.")}
        .onChange(of:scenePhase) {_,phase in
            if phase == .background && controller.phase == .scanning {controller.finishRoom()}
        }
        .onDisappear {controller.close()}
    }

    private func exit(){controller.close();filesChanged();dismiss()}
}
