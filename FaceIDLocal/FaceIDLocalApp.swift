import SwiftUI
import AVFoundation
import UIKit

@main
struct FaceIDLocalApp: App {
    var body: some Scene {WindowGroup {RootView()}}
}

private struct RootView:View {
    @StateObject private var app=AppModel()
    @Environment(\.scenePhase) private var phase
    @State private var enrollment=false
    @State private var exports=false
    @State private var people=false
    @State private var scanConsent=false
    @State private var houseScan=false
    @State private var roomConsent=false
    @State private var planOnly=false
    @State private var roomPreview:RoomModelFile?
    @State private var name=""
    @State private var consent=""
    @State private var confirmed=false
    @State private var deletion:LocalPerson?
    private let blue=Color(red:0.09,green:0.38,blue:0.35)

    var body:some View {
        Group {
            if let page=app.page {CameraPage(app:app,page:page) {exports=true}}
            else {dashboard}
        }
        .tint(blue)
        .sheet(isPresented:$enrollment) {enrollmentSheet}
        .sheet(isPresented:$exports) {exportsSheet}
        .sheet(isPresented:$people) {peopleSheet}
        .fullScreenCover(isPresented:$houseScan) {
            if planOnly {HouseScanView {app.refreshFiles()}.tint(blue)}
            else {DetailedHouseScan {app.refreshFiles()}.tint(blue)}
        }
        .confirmationDialog("Uy skanini boshlash",isPresented:$roomConsent,titleVisibility:.visible) {
            if DetailedHouseController.supported {
                Button("Rangli 3D model (GLB)") {startRoomScan(plan:false)}
            }
            if HouseScanController.supported {
                Button("Xona rejasi (USDZ)") {startRoomScan(plan:true)}
            }
            Button("Bekor qilish",role:.cancel) {}
        } message:{Text("Kameradan foydalanishga ruxsat bo‘lsa, xonalarni bitta seansda ketma-ket skan qiling.")}
        .confirmationDialog("Yuzni 3D skan qilish",isPresented:$scanConsent,titleVisibility:.visible) {
            Button("Rozilik bor, skanni boshlash") {app.startFaceScan()}
            Button("Bekor qilish",role:.cancel) {}
        } message: {Text("Rozilik bilan skan qiling. GLB fayliga yuz shakli va kadr teksturasi yoziladi.")}
        .onChange(of:phase) {_,new in
            if new == .background && app.page != nil {app.closeCamera()}
        }
    }

    private var dashboard:some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:20) {
                    HStack(spacing:10) {
                        Image(systemName:"iphone.gen3").foregroundStyle(blue)
                        Text("Telefonda ishlaydi").font(.subheadline.weight(.medium))
                    }.foregroundStyle(.secondary)
                    VStack(spacing:0) {
                        Button {app.start(.identify)} label: {
                            HStack {
                                Label("Kamera",systemImage:"viewfinder")
                                    .font(.title2.weight(.semibold))
                                Spacer()
                                Image(systemName:"arrow.right")
                            }.padding(20).frame(maxWidth:.infinity)
                        }.buttonStyle(.plain)
                        .foregroundStyle(.white)
                        .background(blue)
                        Divider()
                        Button {
                            name="";consent="";confirmed=false;enrollment=true
                        } label: {
                            action("Odam qo‘shish",icon:"person.badge.plus")
                        }.buttonStyle(.plain).disabled(!app.vaultReady)
                        Divider()
                        Button {people=true} label: {action("Odamlar · \(app.people.count)",icon:"person.2")}
                            .buttonStyle(.plain)
                    }
                    .background(.background,in:RoundedRectangle(cornerRadius:24))
                    .clipShape(RoundedRectangle(cornerRadius:24))
                    .disabled(!app.ready)

                    VStack(alignment:.leading,spacing:8) {
                        Text("Kamera manbasi").font(.headline)
                        Picker("Kamera manbasi",selection:$app.mode) {
                            ForEach(app.available) {Text($0.title).tag($0)}
                        }.pickerStyle(.menu)
                        Button {scanConsent=true} label: {
                            action("3D yuz skani",icon:"cube.transparent")
                        }.buttonStyle(.plain)
                        .disabled(!app.ready || !app.available.contains(where:{$0.usesDepth}))
                        Divider()
                        Button {roomConsent=true} label: {action("Uy skani",icon:"floorplan")}.buttonStyle(.plain)
                        .disabled(!DetailedHouseController.supported && !HouseScanController.supported)
                        if !DetailedHouseController.supported && !HouseScanController.supported {
                            Text("Uy skani uchun LiDAR’li iPhone kerak.").font(.footnote).foregroundStyle(.secondary)
                        }
                        Divider()
                        Button {app.refreshFiles();exports=true} label: {action("3D fayllar",icon:"folder")}.buttonStyle(.plain)
                    }.padding(16)
                    .background(.background,in:RoundedRectangle(cornerRadius:22))
                    Toggle("Tasdiqlangan ismni ovozda aytish",isOn:$app.speak)
                        .padding(.horizontal,4)
                    if !app.status.isEmpty {Text(app.status).font(.footnote).foregroundStyle(.secondary)}
                }.padding(20)
            }.navigationTitle("FaceID Local")
             .background(Color(uiColor:.systemGroupedBackground))
        }
    }

    private func startRoomScan(plan:Bool) {
        planOnly=plan
        app.releaseCameraForRoom {houseScan=true}
    }

    private func action(_ text:String,icon:String)->some View {
        HStack {
            Label(text,systemImage:icon).font(.headline)
            Spacer();Image(systemName:"chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
        }.padding(.vertical,13).padding(.horizontal,12).frame(minHeight:50)
        .contentShape(Rectangle())
    }

    private var enrollmentSheet:some View {
        NavigationStack {
            Form {
                Section("Profil") {
                    TextField("Ism-familiya",text:$name).textInputAutocapitalization(.words)
                    TextField("Rozilik qaydi",text:$consent)
                    Toggle("Surat va yuz belgilarini shu telefonda saqlashga rozilik bor",isOn:$confirmed)
                }
                Section {
                    Button("Besh rakursni olish") {
                        enrollment=false;app.startEnrollment(name:name,consent:consent)
                    }.disabled(!confirmed || name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ||
                               consent.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                }
            }.navigationTitle("Odam qo‘shish").navigationBarTitleDisplayMode(.inline)
        }
    }

    private var peopleSheet:some View {
        NavigationStack {
            List {
                if app.people.isEmpty {Text("Ro‘yxat bo‘sh")}
                ForEach(app.people) {p in
                    NavigationLink {
                        Form {
                            Section("Profil") {
                                LabeledContent("Ism",value:p.name)
                                Text(p.consent)
                                LabeledContent("Qo‘shilgan",value:p.added.formatted(date:.abbreviated,time:.shortened))
                                LabeledContent("Oxirgi tanilgan",value:p.lastSeen?.formatted(date:.abbreviated,time:.standard) ?? "Hali tanilmagan")
                            }
                            Button("Profilni o‘chirish",role:.destructive){deletion=p}
                        }.navigationTitle(p.name)
                    } label: {Text(p.name)}
                }
            }.navigationTitle("Odamlar")
                .confirmationDialog("Profilni o‘chirish",isPresented:Binding(get:{deletion != nil},set:{if !$0 {deletion=nil}})) {
                    Button("O‘chirish",role:.destructive) {if let deletion {app.delete(deletion.id)};deletion=nil}
                } message:{Text("Profil, yuz namunalari va mahalliy vaqt qaydi o‘chadi.")}
        }
    }

    private var exportsSheet:some View {
        NavigationStack {
            List {
                if app.exports.isEmpty {Text("Hali 3D fayl yo‘q")}
                ForEach(app.exports) {file in
                    if file.url.lastPathComponent.hasPrefix("Uy-rangli-"),file.url.pathExtension=="glb" {
                        HStack {
                            Button {roomPreview=RoomModelFile(url:file.url)} label: {
                                Label(file.url.lastPathComponent,systemImage:"cube")
                            }.buttonStyle(.plain).frame(minHeight:44)
                            Spacer()
                            ShareLink(item:file.url) {Image(systemName:"square.and.arrow.up").frame(width:44,height:44)}
                                .buttonStyle(.borderless).accessibilityLabel("Modelni yuborish")
                        }
                    } else {
                        ShareLink(item:file.url) {
                            VStack(alignment:.leading,spacing:4) {
                                Label(file.url.lastPathComponent,systemImage:"square.and.arrow.up")
                                if let triangles=file.triangles {
                                    Text("\(triangles.formatted()) uchburchak").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }.navigationTitle("3D fayllar")
            .safeAreaInset(edge:.bottom) {
                Text("USB orqali Windows’dagi Apple Devices → Files → FaceID Local bo‘limidan saqlang.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .padding().frame(maxWidth:.infinity,alignment:.leading).background(.bar)
            }
            .toolbar {ToolbarItem(placement:.topBarTrailing) {Button("Yopish") {exports=false}}}
            .sheet(item:$roomPreview) {RoomModelPreview(file:$0.url)}
        }
    }
}

private final class CameraPreviewView:UIView {
    override class var layerClass:AnyClass {AVCaptureVideoPreviewLayer.self}
    var preview:AVCaptureVideoPreviewLayer {layer as! AVCaptureVideoPreviewLayer}
}

private struct CameraPreview:UIViewRepresentable {
    let session:AVCaptureSession
    func makeUIView(context:Context)->CameraPreviewView {
        let view=CameraPreviewView()
        view.preview.session=session
        view.preview.videoGravity = .resizeAspect
        orient(view)
        return view
    }
    func updateUIView(_ view:CameraPreviewView,context:Context){orient(view)}
    private func orient(_ view:CameraPreviewView) {
        guard let c=view.preview.connection else{return}
        if c.isVideoRotationAngleSupported(90),c.videoRotationAngle != 90 {c.videoRotationAngle=90}
        if c.isVideoMirroringSupported {
            if c.automaticallyAdjustsVideoMirroring {c.automaticallyAdjustsVideoMirroring=false}
            if c.isVideoMirrored {c.isVideoMirrored=false}
        }
    }
}

private struct CameraPage:View {
    @ObservedObject var app:AppModel
    let page:WorkPage
    let showExports:()->Void
    @State private var dense=false
    @State private var preview=false

    var body:some View {
        VStack(spacing:0) {
            HStack {
                Button {app.closeCamera()} label: {
                    Image(systemName:"chevron.left").frame(width:48,height:48)
                }.accessibilityLabel("Orqaga")
                Text(page == .enroll ? "Besh rakurs" : (page == .scan ? "3D yuz skani" : "Kamera")).font(.headline)
                Spacer()
                Menu {
                    ForEach(app.available.filter {page != .scan || $0.usesDepth}) {source in
                        Button {app.changeCamera(source)} label: {
                            if source==app.mode {Label(source.title,systemImage:"checkmark")}
                            else {Text(source.title)}
                        }
                    }
                } label:{Image(systemName:"camera.rotate").frame(width:48,height:48)}
                .accessibilityLabel("Kamera almashtirish")
                .disabled(app.busy || (page == .enroll && app.poseIndex>0))
            }
            GeometryReader {g in
                let ratio=max(0.1,app.aspect)
                let w=min(g.size.width,g.size.height*ratio),h=w/ratio
                ZStack {
                    CameraPreview(session:app.capture.session).frame(width:w,height:h)
                    ForEach(app.marks) {m in
                        let hue=m.person != nil ? Color.mint:Color.yellow
                        let mw=max(0,m.box.width*w),mh=max(0,m.box.height*h)
                        RoundedRectangle(cornerRadius:14).strokeBorder(hue.opacity(0.75),lineWidth:1.4)
                            .frame(width:mw,height:mh)
                            .position(x:m.box.midX*w,y:m.box.midY*h)
                        ForEach(m.points.indices,id:\.self){i in
                            Circle().fill(hue).frame(width:3.2,height:3.2)
                                .position(x:m.points[i].x*w,y:m.points[i].y*h)
                        }
                        if !m.name.isEmpty {
                            Text(m.name).font(.subheadline.weight(.semibold)).padding(.horizontal,8).padding(.vertical,4)
                                .background(.black.opacity(0.78),in:Capsule()).foregroundStyle(hue)
                                .position(x:min(max(m.box.midX*w,45),max(45,w-45)),y:max(15,m.box.minY*h-13))
                        }
                    }.allowsHitTesting(false).accessibilityHidden(true)
                }
                .frame(width:w,height:h).clipped()
                .frame(maxWidth:.infinity,maxHeight:.infinity)
                .background(.black)
            }
            VStack(alignment:.leading,spacing:10) {
                HStack {
                    Text(app.mode.title).font(.subheadline.weight(.medium))
                    Spacer()
                    Text(app.cameraInfo).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if page == .enroll {
                    Text("\(app.poseIndex) / 5 · \(app.currentPose)").font(.headline)
                    ProgressView(value:Double(app.poseIndex),total:5)
                }
                Text(app.status).font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.updatesFrequently)
                if app.cameraFailure {
                    if AVCaptureDevice.authorizationStatus(for:.video) == .denied,
                       let settings=URL(string:UIApplication.openSettingsURLString) {
                        Link("Kamera ruxsatini ochish",destination:settings)
                            .buttonStyle(.bordered).controlSize(.large)
                    } else {
                        Button("Kamerani qayta ochish"){app.retryCamera()}
                            .buttonStyle(.bordered).controlSize(.large)
                    }
                }
                if page == .enroll {
                    if app.poseIndex==5 {
                        Button("Profilni saqlash"){app.saveEnrollment()}
                            .buttonStyle(.borderedProminent).controlSize(.large).disabled(app.busy)
                    } else {
                        Button{app.takePose()} label:{Label("Suratga olish",systemImage:"camera")}
                            .buttonStyle(.borderedProminent).controlSize(.large).disabled(!app.cameraRunning)
                    }
                }
                if page == .scan {
                    Toggle("1 mln uchburchak rejimi",isOn:$dense).font(.subheadline).disabled(app.busy)
                    HStack {
                        Button("GLB saqlash"){app.exportMesh(dense:dense)}.buttonStyle(.borderedProminent)
                            .disabled(!app.scanDepthValid || app.busy)
                        Button("GLB fayllari",action:showExports).buttonStyle(.bordered)
                        if app.meshPreview != nil {Button("3D ko‘rish") {preview=true}.buttonStyle(.bordered)}
                    }
                }
            }.frame(maxWidth:.infinity,alignment:.leading).padding(16)
        }.background(.background)
         .sheet(isPresented:$preview) {if let payload=app.meshPreview {SurfacePreview(payload:payload)}}
    }
}
