import ARKit
import AVFoundation
import RealityKit
import SwiftUI

@MainActor
final class DetailedHouseController: ObservableObject {
    enum Phase: Equatable { case ready, requesting, scanning, paused, exporting, saved }

    static var supported: Bool {
        ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) &&
        ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    }

    @Published private(set) var phase = Phase.ready
    @Published private(set) var guide = RoomGuide.walls
    @Published private(set) var roomNumber = 1
    @Published private(set) var status = RoomCaptureStatus()
    @Published private(set) var report: RoomScanReport?
    @Published private(set) var progress = 0.0
    @Published private(set) var message = ""
    let session = ARSession()
    private let engine = RoomCaptureEngine()
    private var closed = false

    init() {
        session.delegateQueue = engine.queue
        session.delegate = engine
        engine.statusChanged = { [weak self] value in
            Task { @MainActor in
                guard let self, !self.closed, self.phase == .scanning else { return }
                self.status = value
            }
        }
        engine.interrupted = { [weak self] text in
            Task { @MainActor in
                guard let self, !self.closed, self.phase == .scanning else { return }
                self.pause(text)
            }
        }
    }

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
                message = "Vaqtinchalik kadrlar uchun joy ochilmadi. " + error.localizedDescription
            }
        }
    }

    private func run(reset: Bool) {
        let configuration = ARWorldTrackingConfiguration()
        configuration.sceneReconstruction = .mesh
        configuration.frameSemantics = [.sceneDepth]
        // Plane detection may flatten subtle relief in the reconstructed mesh.
        configuration.planeDetection = []
        configuration.worldAlignment = .gravity
        if !reset { engine.setActive(true) }
        session.run(configuration, options: reset ? [.resetTracking, .removeExistingAnchors] : [])
        message = ""
        phase = .scanning
    }

    func pause(_ reason: String = "") {
        guard phase == .scanning else { return }
        engine.setActive(false)
        session.pause()
        message = reason
        phase = .paused
    }

    func resume() {
        guard phase == .paused else { return }
        run(reset: false)
    }

    func nextGuide() {
        guard phase == .scanning else { return }
        if let next = RoomGuide(rawValue: guide.rawValue + 1) { guide = next }
        else {
            roomNumber += 1
            guide = .walls
        }
        status.guideFrames = 0
        engine.setGuide(guide)
    }

    func save() {
        guard phase == .paused else { return }
        phase = .exporting
        progress = 0
        message = ""
        engine.export { [weak self] value in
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
        session.pause()
        session.delegate = nil
        engine.close()
    }
}

private struct DetailedRoomCamera: UIViewRepresentable {
    let session: ARSession
    let showMesh: Bool

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        view.session = session
        return view
    }

    func updateUIView(_ view: ARView, context: Context) {
        if showMesh { view.debugOptions.insert(.showSceneUnderstanding) }
        else { view.debugOptions.remove(.showSceneUnderstanding) }
    }
}

struct DetailedHouseScan: View {
    @StateObject private var controller = DetailedHouseController()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var showMesh = false
    @State private var preview: RoomModelFile?
    @State private var exit = false
    let filesChanged: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                switch controller.phase {
                case .ready, .requesting: startCard
                case .scanning, .paused: live
                case .exporting: exportCard
                case .saved: resultCard
                }
            }
            .navigationTitle("Rangli uy skani")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Orqaga") {
                        if controller.phase == .ready || controller.phase == .saved { leave() }
                        else { exit = true }
                    }.disabled(controller.phase == .exporting || controller.phase == .requesting)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if controller.phase == .scanning {
                        Button { showMesh.toggle() } label: {
                            Image(systemName: showMesh ? "cube.fill" : "cube").frame(minWidth: 44, minHeight: 44)
                        }.accessibilityLabel(showMesh ? "LiDAR to‘rini yashirish" : "LiDAR to‘rini ko‘rsatish")
                    }
                }
            }
        }
        .sheet(item: $preview) { RoomModelPreview(file: $0.url) }
        .confirmationDialog("Skan seansidan chiqish", isPresented: $exit) {
            Button("Skan seansini bekor qilish", role: .destructive) { leave() }
            Button("Skanerda qolish", role: .cancel) {}
        } message: { Text("Shu seansdagi saqlanmagan kadrlar o‘chadi.") }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { controller.pause("Kamera pauzada. Avvalgi burchakka qarab davom eting.") }
        }
        .onDisappear { controller.close() }
    }

    private var startCard: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Image(systemName: "viewfinder.rectangular").font(.system(size: 38)).foregroundStyle(.tint)
                Text("Xonani rangli 3D modelga oling").font(.title.bold())
                Text("Bir yo‘nalishda sekin aylaning. Devorlardan keyin pol, shift va mayda detallarga yaqinlashing.")
                    .foregroundStyle(.secondary)
                ForEach(RoomGuide.allCases, id: \.rawValue) { guide in
                    Label(guide.title, systemImage: ["door.left.hand.open", "square.grid.3x3", "arrow.up", "magnifyingglass"][guide.rawValue])
                        .font(.headline)
                }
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
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var live: some View {
        VStack(spacing: 0) {
            ZStack {
                DetailedRoomCamera(session: controller.session, showMesh: showMesh)
                    .accessibilityHidden(true)
                if controller.phase == .scanning {
                    coverageGrid
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                } else {
                    Text("Skan pauzada").font(.headline).padding(14).background(.regularMaterial, in: Capsule())
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Xona \(controller.roomNumber) · \(controller.guide.rawValue + 1)/4").font(.caption.weight(.semibold))
                    Text(controller.guide.title).font(.headline)
                }.padding(11).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)).padding(12)
            }
            VStack(alignment: .leading, spacing: 8) {
                let status = controller.status
                HStack(spacing: 12) {
                    Label("\(status.photoCount) rangli kadr", systemImage: "camera").lineLimit(1)
                    Spacer(minLength: 0)
                    if let distance = status.distance {
                        Text(distance, format: .number.precision(.fractionLength(1))) + Text(" m")
                    }
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Text(controller.message.isEmpty ? (status.message.isEmpty ? controller.guide.instruction : status.message) : controller.message)
                    .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                if controller.phase == .scanning {
                    Label("\(status.tiles.filter { $0 }.count)/9 zonada chuqurlik · Raqam joriy kadrga tegishli",
                          systemImage: "viewfinder").font(.caption).foregroundStyle(.secondary)
                    if status.guideFrames < 3 && status.message.isEmpty {
                        Text("Shu sirtni bir necha burchakdan ko‘rsating.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack { scanControls }
                        VStack(alignment: .leading) { scanControls }
                    }
                } else {
                    HStack {
                        Button("Davom etish") { controller.resume() }.buttonStyle(.bordered)
                        Button("GLB saqlash") { controller.save() }.buttonStyle(.borderedProminent)
                    }.controlSize(.large)
                }
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading).background(.background)
        }
    }

    @ViewBuilder private var scanControls: some View {
        Button(controller.guide == .details ? "Keyingi xona" : "Keyingi sirt") { controller.nextGuide() }
            .buttonStyle(.bordered).controlSize(.large)
        Button("Yakunlash") { controller.pause() }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(controller.status.triangleCount < 40)
    }

    private var coverageGrid: some View {
        VStack(spacing: 7) {
            ForEach(0..<3) { row in
                HStack(spacing: 7) {
                    ForEach(0..<3) { col in
                        let valid = controller.status.tiles[row * 3 + col]
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(valid ? Color.mint.opacity(0.85) : Color.white.opacity(0.45),
                                          style: StrokeStyle(lineWidth: 1.5, dash: valid ? [] : [4, 4]))
                            .background(valid ? Color.mint.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 7))
                            .frame(width: 43, height: 43)
                    }
                }
            }
        }.shadow(radius: 2)
    }

    private var exportCard: some View {
        VStack(spacing: 16) {
            ProgressView(value: controller.progress)
            Text("Ranglar 3D sirtlarga joylanmoqda").font(.headline)
            Text("Katta skan biroz vaqt oladi.").foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(28)
    }

    private var resultCard: some View {
        ScrollView {
            if let result = controller.report {
                let ratio = Double(result.textured) / Double(max(1, result.triangles))
                VStack(alignment: .leading, spacing: 16) {
                    Image(systemName: "checkmark.seal.fill").font(.system(size: 38)).foregroundStyle(.tint)
                    Text("Uy modeli saqlandi").font(.title.bold())
                    Text("\(result.triangles.formatted()) uchburchak · \(ratio.formatted(.percent.precision(.fractionLength(0)))) rangli")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if result.clipped { Text("Geometriya chegarasiga yetildi. Qolgan joylarni alohida seansda skan qiling.") }
                    if ratio < 0.9 { Text("Rangi aniqlanmagan sirtlar modelda kulrang ko‘rinadi.") }
                    Button("3D modelni ko‘rish") { preview = RoomModelFile(url: result.file) }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                    ShareLink(item: result.file) { Label("GLB yuborish yoki saqlash", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.bordered).controlSize(.large)
                }.padding(28).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func leave() {
        controller.close()
        filesChanged()
        dismiss()
    }
}
