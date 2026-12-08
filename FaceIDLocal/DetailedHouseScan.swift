import ARKit
import AVFoundation
import RoomPlan
import SceneKit
import SwiftUI
import UIKit

@MainActor
final class DetailedHouseController: ObservableObject {
    enum Phase: Equatable { case ready, requesting, scanning, paused, exporting, saved }

    static var supported: Bool {
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) ||
        ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) ||
        ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth)
    }

    @Published private(set) var phase = Phase.ready
    @Published private(set) var status = RoomCaptureStatus()
    @Published private(set) var report: RoomScanReport?
    @Published private(set) var progress = 0.0
    @Published private(set) var message = ""
    @Published private(set) var outlines = [RoomOutline]()
    @Published private(set) var guidance = ""
    @Published private(set) var transition = false
    let session = ARSession()
    let liveModel = LiveRoomModel()
    private let engine = RoomCaptureEngine()
    private let layoutDelegate = HouseLayoutDelegate()
    private var layout: RoomCaptureSession?
    private var layoutRunning = false
    private var layoutStopping = false
    private var layoutSuspended = false
    private var geometryMissingSince: TimeInterval?
    private var triedRecovery = false
    private var current = [RoomOutline]()
    private var completed = [RoomOutline]()
    private var doorways = RoomPassage()
    private var lastCrossing: TimeInterval = 0
    private var closed = false

    init() {
        session.delegateQueue = engine.queue
        session.delegate = engine
        engine.statusChanged = { [weak self] value in
            Task { @MainActor in self?.receive(value) }
        }
        engine.previewChanged = { [weak self] updates, removed in
            Task { @MainActor in
                guard let self, !self.closed, self.phase == .scanning else { return }
                self.liveModel.apply(updates, removing: removed)
            }
        }
        engine.interrupted = { [weak self] text in
            Task { @MainActor in self?.pause(text) }
        }
        layoutDelegate.update = { [weak self] latest in
            Task { @MainActor in
                guard let self, self.layoutRunning, !self.layoutStopping, !self.closed else { return }
                self.current = latest
                self.outlines = Self.merge(self.completed, with: latest)
            }
        }
        layoutDelegate.instruction = { [weak self] hint in
            Task { @MainActor in
                guard let self, self.layoutRunning, !self.layoutStopping, !self.closed else { return }
                self.guidance = hint
            }
        }
        layoutDelegate.finished = { [weak self] in
            Task { @MainActor in self?.layoutEnded() }
        }
    }

    var canSave: Bool { status.triangleCount >= 40 && status.photoCount > 0 }

    func start() {
        guard phase == .ready, Self.supported else { return }
        phase = .requesting
        Task {
            var allowed = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                allowed = await AVCaptureDevice.requestAccess(for: .video)
            }
            guard !closed else { return }
            guard allowed else {
                phase = .ready
                message = "Kamera ruxsatini Sozlamalarda yoqing."
                return
            }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Uy-skan-" + UUID().uuidString)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
                engine.start(directory: directory)
                run(reset: true)
            } catch {
                phase = .ready
                message = "Kadrlarni yozish uchun bo‘sh joyni tekshiring."
            }
        }
    }

    private func run(reset: Bool) {
        if !reset { engine.setActive(true) }
        runTracking(reset: reset)
        phase = .scanning
        message = ""
        geometryMissingSince = nil
        startLayout()
    }

    private func runTracking(reset: Bool) {
        let configuration = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) { configuration.sceneReconstruction = .mesh }
        let both: ARConfiguration.FrameSemantics = [.sceneDepth, .smoothedSceneDepth]
        if ARWorldTrackingConfiguration.supportsFrameSemantics(both) { configuration.frameSemantics = both }
        else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { configuration.frameSemantics = .sceneDepth }
        else if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            configuration.frameSemantics = .smoothedSceneDepth
        }
        configuration.planeDetection = []
        configuration.worldAlignment = .gravity
        session.run(configuration, options: reset ? [.resetTracking, .removeExistingAnchors] : [])
    }

    private func startLayout() {
        guard !closed, phase == .scanning, RoomCaptureSession.isSupported,
              !layoutRunning, !layoutStopping, !layoutSuspended else { return }
        if layout == nil {
            let room = RoomCaptureSession(arSession: session)
            room.delegate = layoutDelegate
            layout = room
        }
        layoutRunning = true
        layout?.run(configuration: RoomCaptureSession.Configuration())
    }

    private func stopLayout() {
        guard layoutRunning, !layoutStopping else { return }
        completed = Self.merge(completed, with: current)
        current.removeAll()
        layoutStopping = true
        layout?.stop(pauseARSession: false)
    }

    private func layoutEnded() {
        guard !closed else { return }
        let expected = layoutStopping
        completed = Self.merge(completed, with: current)
        current.removeAll()
        layoutRunning = false
        layoutStopping = false
        guidance = ""
        if expected { startLayout() }
        else if phase == .scanning {
            Task {
                try? await Task.sleep(for: .seconds(2))
                startLayout()
            }
        }
    }

    private func receive(_ status: RoomCaptureStatus) {
        guard !closed, phase == .scanning else { return }
        self.status = status
        if transition && status.timestamp - lastCrossing > 3 { transition = false }
        guard let position = status.camera else {
            doorways.resetApproaches()
            return
        }
        if status.triangleCount > 0 || status.hasSensorDepth {
            geometryMissingSince = nil
            if layoutSuspended {
                layoutSuspended = false
                startLayout()
            }
        } else {
            let since = geometryMissingSince ?? status.timestamp
            geometryMissingSince = since
            if !triedRecovery && status.timestamp - since > 6 {
                triedRecovery = true
                layoutSuspended = true
                stopLayout()
                runTracking(reset: false)
            }
        }
        if layoutRunning && !layoutStopping && doorways.crossing(position, at: status.timestamp, through: outlines) {
            lastCrossing = status.timestamp
            transition = true
            stopLayout()
        }
    }

    private static func merge(_ old: [RoomOutline], with latest: [RoomOutline]) -> [RoomOutline] {
        var list = old
        for item in latest {
            if let index = list.firstIndex(where: { $0.identifier == item.identifier || $0.sharesSurface(with: item) }) {
                if list[index].kind != .door || item.kind == .door { list[index] = item }
            } else { list.append(item) }
        }
        return list
    }

    func pause(_ reason: String) {
        guard !closed, phase == .scanning else { return }
        phase = .paused
        message = reason
        doorways.resetApproaches()
        engine.setActive(false)
        stopLayout()
        session.pause()
    }

    func resume() {
        guard phase == .paused else { return }
        run(reset: false)
    }

    func save() {
        guard (phase == .scanning || phase == .paused), canSave else { return }
        phase = .exporting
        progress = 0
        message = ""
        engine.setActive(false)
        stopLayout()
        session.pause()
        engine.export(landmarks: outlines) { [weak self] value in
            Task { @MainActor in
                if let self, !self.closed, self.phase == .exporting { self.progress = value }
            }
        } completion: { [weak self] result in
            Task { @MainActor in
                guard let self, !self.closed else { return }
                switch result {
                case .success(let report):
                    self.report = report
                    self.phase = .saved
                    self.engine.close()
                case .failure(let error):
                    self.phase = .paused
                    self.message = error.localizedDescription
                }
            }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        stopLayout()
        layout?.delegate = nil
        session.pause()
        session.delegate = nil
        engine.close()
    }
}

struct DetailedHouseScan: View {
    @StateObject private var controller = DetailedHouseController()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var preview: RoomModelFile?
    @State private var exit = false
    let filesChanged: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                switch controller.phase {
                case .ready, .requesting: startCard
                case .scanning, .paused: scanView
                case .exporting: exportView
                case .saved: resultView
                }
            }
            .navigationTitle("Uy skani")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Orqaga") {
                        if controller.phase == .ready || controller.phase == .saved { leave() }
                        else { exit = true }
                    }.disabled(controller.phase == .exporting || controller.phase == .requesting)
                }
            }
        }
        .sheet(item: $preview) { RoomModelPreview(file: $0.url) }
        .confirmationDialog("Uy skanidan chiqish", isPresented: $exit) {
            Button("Skan seansini bekor qilish", role: .destructive) { leave() }
            Button("Skanerda qolish", role: .cancel) {}
        } message: { Text("Saqlanmagan seans tugatiladi.") }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { controller.pause("Kamera pauzada. Oldingi burchakka qarab davom eting.") }
        }
        .onDisappear { controller.close() }
    }

    private var startCard: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 19) {
                Image(systemName: "viewfinder.rectangular").font(.system(size: 44)).foregroundStyle(.tint)
                Text("Uyni bir yurishda skan qiling").font(.largeTitle.bold())
                Text("Devor, eshik va derazalarni asta ko‘rsating. Ochiq eshikdan keyingi xonaga o‘ting. Gilam va mebel detallarini olish uchun ularga yaqinlashing.")
                    .foregroundStyle(.secondary)
                if !controller.message.isEmpty {
                    Text(controller.message).foregroundStyle(.secondary)
                    if let url = URL(string: UIApplication.openSettingsURLString),
                       AVCaptureDevice.authorizationStatus(for: .video) == .denied {
                        Button("Sozlamalarni ochish") { openURL(url) }
                    }
                }
                if controller.phase == .requesting { ProgressView() }
                else {
                    Button("Skanerlashni boshlash") { controller.start() }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                }
            }.padding(26).frame(maxWidth: .infinity, alignment: .leading)
        }.background(Color(uiColor: .systemGroupedBackground))
    }

    private var scanView: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                HouseCamera(session: controller.session, outlines: controller.outlines, running: controller.phase == .scanning)
                    .accessibilityHidden(true)
                if controller.phase == .scanning {
                    let note = controller.transition ? "O‘tish aniqlandi · skan davom etmoqda" :
                        (controller.status.message.isEmpty ? controller.guidance : controller.status.message)
                    if !note.isEmpty {
                        Text(note).font(.subheadline.weight(.semibold))
                            .padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                            .padding(12)
                    }
                } else {
                    Text(controller.message).font(.subheadline.weight(.medium))
                        .padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)).padding(12)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Jonli 3D model", systemImage: "cube").font(.headline)
                    Spacer()
                    Text("\(controller.status.photoCount) kadr").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                LiveRoomPanel(model: controller.liveModel, height: 151, placeholder: modelStatus)
                HStack {
                    if controller.phase == .paused {
                        Button("Davom etish") { controller.resume() }.buttonStyle(.bordered)
                    } else {
                        Text("Xonalar orasida sekin yuring.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 6)
                    Button { controller.save() } label: {
                        Label("Uyni saqlash", systemImage: "arrow.down.to.line")
                    }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!controller.canSave)
                }
            }.padding(14).background(Color(uiColor: .systemBackground))
        }
    }

    private var modelStatus: String {
        if controller.status.triangleCount > 0 { return "O‘lchangan sirtlar chizilmoqda" }
        if controller.status.photoCount > 0 { return "Rangli kadrlar olindi. LiDAR sirtlari hali kelmadi." }
        return "Kamera va LiDAR tayyorlanmoqda"
    }

    private var exportView: some View {
        VStack(spacing: 17) {
            LiveRoomPanel(model: controller.liveModel, height: 220)
            ProgressView(value: controller.progress)
            Text("Rangli uy modeli saqlanmoqda").font(.headline)
        }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var resultView: some View {
        ScrollView {
            if let result = controller.report {
                let fraction = Double(result.textured) / Double(max(1, result.triangles))
                VStack(alignment: .leading, spacing: 16) {
                    Text("Uy modeli saqlandi").font(.title.bold())
                    LiveRoomPanel(model: controller.liveModel, height: 255)
                    Text("\(result.triangles.formatted()) uchburchak · \(fraction.formatted(.percent.precision(.fractionLength(0)))) rangli")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if result.clipped { Text("Geometriya hajmi seans chegarasiga yetdi.") }
                    Button("3D modelni ochish") { preview = RoomModelFile(url: result.file) }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                    ShareLink(item: result.file) { Label("GLB faylini yuborish", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.bordered).controlSize(.large)
                }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func leave() {
        controller.close()
        filesChanged()
        dismiss()
    }
}

private struct LiveRoomPanel: View {
    @ObservedObject var model: LiveRoomModel
    let height: CGFloat
    var placeholder = "3D model tayyorlanmoqda"

    var body: some View {
        ZStack {
            Color(red: 0.07, green: 0.09, blue: 0.11)
            if model.hasGeometry {
                SceneView(scene: model.scene, pointOfView: model.camera, preferredFramesPerSecond: 30)
                    .accessibilityLabel("Skan qilingan rangli model")
            } else {
                Label(placeholder, systemImage: "viewfinder")
                    .font(.footnote).foregroundStyle(.white.opacity(0.84))
                    .multilineTextAlignment(.center).padding()
            }
        }.frame(height: height).frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}
