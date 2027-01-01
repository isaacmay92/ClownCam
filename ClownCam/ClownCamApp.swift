import SwiftUI
import PhotosUI
import AVKit
import MetalKit
import CoreImage

@main
struct ClownCamApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

/// Shows the covered frames, so the screen matches what gets saved.
final class PreviewView: MTKView, MTKViewDelegate {
    private let gpu = MTLCreateSystemDefaultDevice()!
    private lazy var commands = gpu.makeCommandQueue()!
    private lazy var ci = CIContext(mtlDevice: gpu)
    private var image: CIImage?
    private let pendingLock = NSLock()
    private var pending = false
    private var imageFrame = CGRect.zero
    var onTap: ((CGPoint, Bool) -> Void)?
    var surround = CIColor.black

    init() {
        super.init(frame: .zero, device: nil)
        device = gpu
        framebufferOnly = false
        isPaused = true
        enableSetNeedsDisplay = false
        delegate = self
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap(_:))))
        addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(hold(_:))))
    }
    required init(coder: NSCoder) { fatalError() }

    func show(_ next: CIImage) {
        // Never queue up frames behind a busy screen.
        pendingLock.lock(); defer { pendingLock.unlock() }
        if pending { return }
        pending = true
        DispatchQueue.main.async {
            self.image = next
            self.draw()
            self.pendingLock.lock(); self.pending = false; self.pendingLock.unlock()
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let image, let drawable = currentDrawable, let buffer = commands.makeCommandBuffer() else { return }
        let size = drawableSize
        let scale = min(size.width / image.extent.width, size.height / image.extent.height)
        var out = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        out = out.transformed(by: CGAffineTransform(translationX: (size.width - out.extent.width) / 2 - out.extent.minX,
                                                    y: (size.height - out.extent.height) / 2 - out.extent.minY))
        imageFrame = out.extent
        let back = CIImage(color: surround).cropped(to: CGRect(origin: .zero, size: size))
        ci.render(out.composited(over: back), to: drawable.texture, commandBuffer: buffer,
                  bounds: CGRect(origin: .zero, size: size), colorSpace: CGColorSpaceCreateDeviceRGB())
        buffer.present(drawable)
        buffer.commit()
    }

    private func send(_ g: UIGestureRecognizer, lock: Bool) {
        guard imageFrame.width > 0 else { return }
        let p = g.location(in: self)
        let k = drawableSize.width / max(bounds.width, 1)
        let x = (p.x * k - imageFrame.minX) / imageFrame.width
        let y = (p.y * k - (drawableSize.height - imageFrame.maxY)) / imageFrame.height
        if (0...1).contains(x), (0...1).contains(y) { onTap?(CGPoint(x: x, y: y), lock) }
    }
    @objc private func tap(_ g: UITapGestureRecognizer) { send(g, lock: false) }
    @objc private func hold(_ g: UILongPressGestureRecognizer) { if g.state == .began { send(g, lock: true) } }
}

struct Preview: UIViewRepresentable {
    let engine: CameraEngine
    let lit: Bool
    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        engine.onFrame = { [weak view] in view?.show($0) }
        view.onTap = { [weak engine] in engine?.focus($0, lock: $1) }
        return view
    }
    func updateUIView(_ uiView: PreviewView, context: Context) { uiView.surround = lit ? .white : .black }
}

private extension View {
    /// Hides a control but keeps its space, so nothing else moves.
    func hidden(while hide: Bool) -> some View {
        opacity(hide ? 0 : 1).allowsHitTesting(!hide).accessibilityHidden(hide)
    }
}

struct ContentView: View {
    @StateObject private var engine = CameraEngine()
    @Environment(\.scenePhase) private var phase
    @State private var showSettings = false
    @State private var grid = false
    @State private var coverItem: PhotosPickerItem?
    @State private var coverThumb = Cover.thumbnail
    @State private var coverBuiltIn = Cover.current
    @State private var coverError = false
    @State private var pinchStart: CGFloat?
    @State private var usualBrightness: CGFloat?

    private func bind<T>(_ key: WritableKeyPath<Settings, T>) -> Binding<T> {
        Binding(get: { engine.settings[keyPath: key] },
                set: { value in engine.update { $0[keyPath: key] = value } })
    }

    /// Full brightness while the screen is the light; the user's own level again afterwards.
    private func setBrightness(full: Bool) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard let screen = scene?.screen else { return }
        if full {
            if usualBrightness == nil { usualBrightness = screen.brightness }
            screen.brightness = 1
        } else if let level = usualBrightness {
            screen.brightness = level
            usualBrightness = nil
        }
    }

    /// Controls are black on the white screen light, white otherwise.
    private var ink: Color { engine.lit ? .black : .white }

    var body: some View {
        VStack(spacing: 14) {
            topBar
            ZStack {
                Preview(engine: engine, lit: engine.lit)
                    .gesture(MagnificationGesture()
                        .onChanged { value in
                            let start = pinchStart ?? engine.zoom
                            pinchStart = start
                            engine.setZoom(start * value)
                        }
                        .onEnded { _ in pinchStart = nil })
                if grid { gridLines }
                if engine.countdown > 0 { Text("\(engine.countdown)").font(.system(size: 120, weight: .thin)) }
                VStack {
                    if engine.locked { badge("AE/AF LOCK") }
                    if !engine.message.isEmpty { badge(engine.message) }
                    Spacer()
                    zoomBar
                }.padding(8)
            }
            // A smaller picture leaves more of the screen to give light.
            .padding(.horizontal, engine.lit ? 80 : 0)
            modeBar
            bottomBar
        }
        .background((engine.lit ? Color.white : Color.black).ignoresSafeArea())
        .foregroundStyle(ink)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showSettings) { settingsSheet }
        // Volume buttons, Camera Control and AirPods presses.
        .onCameraCaptureEvent { event in if event.phase == .ended { engine.shutter() } }
        .onAppear { engine.start() }
        .onChange(of: engine.lit) { _, lit in setBrightness(full: lit && phase == .active) }
        .onChange(of: phase) { _, new in
            setBrightness(full: engine.lit && new == .active)
            if new == .active { engine.start() } else if new == .background { engine.stop() }
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text).font(.footnote.bold()).foregroundStyle(.white).padding(8).background(.black.opacity(0.6), in: Capsule())
    }

    /// Only the shutter, zoom and screen light stay on show while capturing.
    private var capturing: Bool { engine.recording || engine.lit || engine.busy && engine.settings.mode == .pano }

    /// The flash only shows where it does something.
    private var flashWorks: Bool {
        let s = engine.settings
        switch s.mode {
        case .photo: return !s.night && !s.usesScreenLight
        case .pano: return false
        case .dual: return true
        default: return !s.front      // there is no light on the front to film with
        }
    }

    private var topBar: some View {
        HStack {
            if flashWorks, !capturing {
                Button {
                    let all = Flash.allCases
                    let next = all[(all.firstIndex(of: engine.settings.flash)! + 1) % all.count]
                    engine.update { $0.flash = next }
                } label: { Label(engine.settings.flash.rawValue, systemImage: "bolt.fill") }
                .disabled(engine.recording || engine.busy)
            }
            if engine.settings.front || engine.settings.mode == .dual {
                Button { engine.toggleScreenLight() } label: {
                    Label(engine.settings.screenLight ? "Screen light on" : "Screen light off",
                          systemImage: engine.settings.screenLight ? "sun.max.fill" : "sun.max")
                }
                .foregroundStyle(engine.settings.screenLight && !engine.lit ? .yellow : ink)
                .disabled(engine.busy)
                .hidden(while: engine.lit && !engine.recording)   // it can't be switched during a photo
            }
            Spacer()
            Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
                .disabled(engine.recording || engine.busy)
                .hidden(while: capturing)
        }
        .padding(.horizontal)
    }

    private var gridLines: some View {
        GeometryReader { g in
            Path { p in
                for i in 1...2 {
                    let x = g.size.width * CGFloat(i) / 3, y = g.size.height * CGFloat(i) / 3
                    p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: g.size.height))
                    p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: g.size.width, y: y))
                }
            }.stroke(.white.opacity(0.35), lineWidth: 0.5)
        }.allowsHitTesting(false)
    }

    private var zoomBar: some View {
        HStack {
            ForEach(engine.zoomLabels, id: \.self) { z in
                Button(String(format: "%gx", Double(z))) { engine.setZoom(z) }
                    .font(.caption.bold()).frame(width: 40, height: 40)
                    .background(.black.opacity(0.5), in: Circle())
                    .foregroundStyle(abs(engine.zoom - z) < 0.05 ? .yellow : .white)
            }
        }
    }

    private var modeBar: some View {
        ScrollViewReader { bar in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 20) {
                    ForEach(Mode.allCases) { m in
                        Button(m.rawValue) { engine.update { $0.mode = m } }
                            .font(.caption.bold())
                            .foregroundStyle(engine.settings.mode == m ? (engine.lit ? .orange : .yellow) : ink)
                    }
                }.padding(.horizontal)
            }
            // Keep the chosen mode in the middle, so its neighbours are never cut off.
            .onAppear { bar.scrollTo(engine.settings.mode.id, anchor: .center) }
            .onChange(of: engine.settings.mode) { _, mode in
                withAnimation { bar.scrollTo(mode.id, anchor: .center) }
            }
        }
        .disabled(engine.recording || engine.busy)
        .hidden(while: capturing)
    }

    private var bottomBar: some View {
        HStack {
            Button { if let url = URL(string: "photos-redirect://") { UIApplication.shared.open(url) } }
                label: { Image(systemName: "photo.on.rectangle").font(.title2) }
                .hidden(while: capturing)
            Spacer()
            Button { engine.shutter() } label: {
                ZStack {
                    Circle().stroke(ink, lineWidth: 4).frame(width: 74, height: 74)
                    RoundedRectangle(cornerRadius: engine.recording ? 6 : 31)
                        .fill(engine.settings.mode.isMovie ? Color.red : ink)
                        .frame(width: engine.recording ? 32 : 62, height: engine.recording ? 32 : 62)
                }
            }
            .opacity(engine.busy && engine.settings.mode != .pano ? 0.4 : 1)
            Spacer()
            Button { engine.update { $0.front.toggle() } }
                label: { Image(systemName: "arrow.triangle.2.circlepath.camera").font(.title2) }
                .disabled(engine.recording || engine.busy || engine.settings.mode == .dual)
                .hidden(while: capturing || engine.settings.mode == .dual)
        }
        .padding(.horizontal, 32)
    }

    private func loadCover(_ item: PhotosPickerItem) async {
        let data = try? await item.loadTransferable(type: Data.self)
        let ok = await Task.detached { data.map { Cover.choose($0) } ?? false }.value
        await MainActor.run {
            coverError = !ok
            refreshCover()
            coverItem = nil   // so the same picture can be picked again
        }
    }

    private func refreshCover() {
        coverThumb = Cover.thumbnail
        coverBuiltIn = Cover.current
    }

    private var coverSection: some View {
        Section {
            if let coverThumb {
                Image(uiImage: coverThumb).resizable().scaledToFit()
                    .frame(maxWidth: .infinity).frame(height: 120)
            }
            ForEach(Cover.BuiltIn.allCases, id: \.self) { item in
                Button {
                    Cover.use(item)
                    coverError = false
                    refreshCover()
                } label: {
                    HStack {
                        Text(item.rawValue)
                        Spacer()
                        if coverBuiltIn == item { Image(systemName: "checkmark") }
                    }
                }
            }
            PhotosPicker("Choose from Photos", selection: $coverItem, matching: .images)
            if coverError { Text("That image could not be used. The cover was not changed.").foregroundStyle(.red) }
        } header: {
            Text("Face cover")
        } footer: {
            Text("See-through areas over the face are filled with black.")
        }
        .onChange(of: coverItem) { _, item in
            if let item { Task { await loadCover(item) } }
        }
    }

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                coverSection
                Section("Photo") {
                    Picker("Aspect", selection: bind(\.aspect)) {
                        ForEach(Aspect.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    Picker("Style", selection: bind(\.style)) {
                        ForEach(Style.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    Toggle("Live Photo (Beta)", isOn: bind(\.livePhoto))
                    Toggle("Night mode (Beta)", isOn: bind(\.night))
                }
                Section("Video") {
                    Toggle("Action mode (Beta)", isOn: bind(\.actionMode))
                }
                Section("Camera") {
                    Picker("Timer", selection: bind(\.timer)) {
                        ForEach([0, 3, 5, 10], id: \.self) { Text($0 == 0 ? "Off" : "\($0) s").tag($0) }
                    }
                    VStack(alignment: .leading) {
                        Text(String(format: "Exposure %+.1f", engine.settings.exposure))
                        Slider(value: bind(\.exposure), in: -2...2, step: 0.1)
                    }
                    Toggle("Mirror Front Camera photos", isOn: bind(\.mirrorFront))
                    Toggle("Save location", isOn: bind(\.saveLocation))
                    Toggle("Grid", isOn: $grid)
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { showSettings = false } }
        }
    }
}
