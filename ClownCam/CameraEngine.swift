import AVFoundation
import CoreImage
import CoreLocation
import Vision
import UIKit

/// Owns the camera. Everything mutable is touched only on `queue`.
final class CameraEngine: NSObject, ObservableObject {
    // UI state (main thread)
    @Published var settings = Settings()
    @Published var recording = false
    @Published var busy = false
    @Published var countdown = 0
    @Published var message = ""
    @Published var zoomLabels: [CGFloat] = [1]
    @Published var zoom: CGFloat = 1
    @Published var locked = false
    @Published var lit = false          // the screen is acting as a light

    let queue = DispatchQueue(label: "clowncam.camera")
    var onFrame: ((CIImage) -> Void)?

    private var cfg = Settings()
    // Both sessions live as long as the app. Releasing one while its outputs had moved
    // to another made AVFoundation abort on launch.
    private let singleSession = AVCaptureSession()
    private lazy var multiSession = AVCaptureMultiCamSession()
    private lazy var session: AVCaptureSession = singleSession
    private var configured = false
    private var device: AVCaptureDevice?
    private var frontDevice: AVCaptureDevice?
    private var videoOut = AVCaptureVideoDataOutput()
    private var frontOut = AVCaptureVideoDataOutput()
    private var audioOut = AVCaptureAudioDataOutput()
    private var photoOut = AVCapturePhotoOutput()
    private var faceOut = AVCaptureMetadataOutput()
    private var cameraFaces: (boxes: [CGRect], time: Double) = ([], 0)
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationWatch: NSKeyValueObservation?

    private let overlay = FaceOverlay()
    private let frontOverlay = FaceOverlay()
    private let stillOverlay = FaceOverlay()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var lastPreview = CMTime.zero
    private let pool = BufferPool()
    private let livePool = BufferPool()
    private let pipPool = BufferPool()

    private var recorder: MovieRecorder?
    private var wantsRecording = false
    private var lapseStart = CMTime.invalid, lapseLast = CMTime.invalid
    private var lapseIndex: Int64 = 0
    private var frontImage: CIImage?

    private var liveRing: [(CVPixelBuffer, CMTime)] = []
    private var livePending: (data: Data, id: String, shot: CMTime, location: CLLocation?)?
    private var lastTime = CMTime.zero
    private var frameSize = CGSize(width: 1, height: 1)

    private var nightSum: CIImage?
    private var nightCount = 0, nightTarget = 0

    private var panoStrips: [CIImage] = []
    private var panoPrevious: CIImage?
    private var panoActive = false
    private var panoWidth: CGFloat = 0

    private let location = CLLocationManager()
    private var darkFrames = 0
    private var torchDecided = true

    // MARK: - Setup

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            guard ok else { self.say("Allow camera access in Settings"); return }
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                self.queue.async {
                    // start() runs again when the permission prompts close.
                    if !self.configured { self.configure() }
                    else if !self.session.isRunning { self.session.startRunning() }
                }
            }
        }
    }

    func stop() {
        queue.async {
            if self.wantsRecording { self.endRecording() }
            self.setLit(false)
            self.session.stopRunning()
        }
    }

    /// Apply a settings change from the UI.
    func update(_ change: (inout Settings) -> Void) {
        guard !recording, !busy else { return }
        var next = settings
        change(&next)
        settings = next
        UserDefaults.standard.set(next.screenLight, forKey: "screenLight")
        if next.saveLocation {
            location.requestWhenInUseAuthorization()
            location.startUpdatingLocation()
        }
        queue.async {
            let old = self.cfg
            self.cfg = next
            let rebuild = old.mode != next.mode || old.front != next.front
                || old.actionMode != next.actionMode
            if rebuild { self.configure() } else { self.applyExposure() }
        }
    }

    /// Unlike other settings, this can change during a recording: it does not touch the camera.
    func toggleScreenLight() {
        guard recording else { update { $0.screenLight.toggle() }; return }
        settings.screenLight.toggle()
        let on = settings.screenLight
        UserDefaults.standard.set(on, forKey: "screenLight")
        lit = settings.usesScreenLight
        queue.async { self.cfg.screenLight = on }
    }

    private func camera(front: Bool, virtual: Bool) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = front || !virtual
            ? [.builtInWideAngleCamera]
            : [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video,
                                                position: front ? .front : .back).devices.first
    }

    private let pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    private var spec: VideoSpec?       // nil in Photo and Pano

    private func format(_ d: AVCaptureDevice, _ spec: VideoSpec, subtype: OSType) -> AVCaptureDevice.Format? {
        d.formats.first { f in
            let dim = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return dim.width == spec.width && dim.height == spec.height
                && CMFormatDescriptionGetMediaSubType(f.formatDescription) == subtype
                && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(spec.fps) && $0.minFrameRate <= Double(spec.fps) }
        }
    }

    private func configure() {
        session.stopRunning()
        session.beginConfiguration()
        session.controls.forEach { session.removeControl($0) }
        for o in session.outputs { session.removeOutput(o) }
        for i in session.inputs { session.removeInput(i) }
        session.commitConfiguration()
        // Fresh outputs each time, so none is ever shared between sessions.
        videoOut = AVCaptureVideoDataOutput()
        frontOut = AVCaptureVideoDataOutput()
        audioOut = AVCaptureAudioDataOutput()
        photoOut = AVCapturePhotoOutput()
        faceOut = AVCaptureMetadataOutput()
        cameraFaces = ([], 0)
        configured = true
        overlay.reset(); frontOverlay.reset()
        liveRing = []; livePending = nil; frontImage = nil; panoActive = false

        spec = nil
        if cfg.mode == .dual { configureDual(); return }
        session = singleSession

        // The multi-lens camera is preferred; the wide lens is used for formats it lacks.
        let virtual = camera(front: cfg.front, virtual: true), wide = camera(front: cfg.front, virtual: false)
        var chosen = virtual
        var wanted: [VideoSpec] = []
        if cfg.mode == .video { wanted = VideoSpec.video }
        if cfg.mode == .slomo { wanted = VideoSpec.slomo }
        if cfg.mode == .timeLapse { wanted = [.standard] }
        // A hot phone slows down, which would hurt face covering most.
        if cfg.mode == .video, ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            wanted = [.standard]
        }
        search: for s in wanted {
            for d in [virtual, wide].compactMap({ $0 }) where format(d, s, subtype: pixelFormat) != nil {
                chosen = d; spec = s
                break search
            }
        }
        if !wanted.isEmpty, spec == nil { say("This mode is not available on this camera") }
        guard let d = chosen, let input = try? AVCaptureDeviceInput(device: d) else {
            say("No camera available"); return
        }
        device = d

        session.beginConfiguration()
        session.automaticallyConfiguresCaptureDeviceForWideColor = true
        if session.canAddInput(input) { session.addInput(input) }
        if cfg.mode.isMovie, cfg.mode != .timeLapse { addAudio(session) }
        videoOut.alwaysDiscardsLateVideoFrames = true
        videoOut.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(videoOut) { session.addOutput(videoOut) }
        if session.canAddOutput(faceOut) {
            session.addOutput(faceOut)
            if faceOut.availableMetadataObjectTypes.contains(.face) {
                faceOut.metadataObjectTypes = [.face]
                faceOut.setMetadataObjectsDelegate(self, queue: queue)
            }
        }
        if cfg.mode == .photo {
            session.sessionPreset = .photo
            if session.canAddOutput(photoOut) { session.addOutput(photoOut) }
            photoOut.maxPhotoQualityPrioritization = .quality
        }
        if let s = spec {
            if let f = format(d, s, subtype: pixelFormat), (try? d.lockForConfiguration()) != nil {
                d.activeFormat = f
                let duration = CMTime(value: 1, timescale: CMTimeScale(s.fps))
                d.activeVideoMinFrameDuration = duration
                d.activeVideoMaxFrameDuration = duration
                d.unlockForConfiguration()
            }
        }
        videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]
        session.commitConfiguration()

        if spec == nil, (try? d.lockForConfiguration()) != nil {
            // In low light the camera slows to about 15 fps, which smears faces until they can't be
            // recognised. Holding 30 fps halves the blur, at the cost of a darker picture.
            let steady = CMTime(value: 1, timescale: 30)
            if d.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }) {
                d.activeVideoMaxFrameDuration = steady
            }
            d.unlockForConfiguration()
        }
        if cfg.mode == .photo, let largest = d.activeFormat.supportedMaxPhotoDimensions.last {
            photoOut.maxPhotoDimensions = largest
        }
        rotation = AVCaptureDevice.RotationCoordinator(device: d, previewLayer: nil)
        rotationWatch = rotation?.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] _, _ in
            self?.queue.async { self?.applyRotation() }
        }
        applyRotation()
        addCameraControls(d)
        setDisplayZoom(1, on: d)
        applyExposure()
        session.startRunning()
        publishCapabilities(d)
    }

    private func configureDual() {
        guard AVCaptureMultiCamSession.isMultiCamSupported,
              let back = camera(front: false, virtual: false), let front = camera(front: true, virtual: false) else {
            say("Dual capture is not supported on this iPhone"); return
        }
        let multi = multiSession
        session = multi
        device = back; frontDevice = front
        multi.beginConfiguration()
        for (d, out) in [(back, videoOut), (front, frontOut)] {
            guard let input = try? AVCaptureDeviceInput(device: d) else { continue }
            multi.addInputWithNoConnections(input)
            multi.addOutputWithNoConnections(out)
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(self, queue: queue)
            if let port = input.ports(for: .video, sourceDeviceType: d.deviceType, sourceDevicePosition: d.position).first {
                let c = AVCaptureConnection(inputPorts: [port], output: out)
                if multi.canAddConnection(c) {
                    multi.addConnection(c)
                    if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
                }
            }
            let match = d.formats.first {
                let dim = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                return $0.isMultiCamSupported && dim.width == 1920 && dim.height == 1080
            }
            if let match, (try? d.lockForConfiguration()) != nil {
                d.activeFormat = match
                d.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
                d.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
                d.unlockForConfiguration()
            }
        }
        if let mic = AVCaptureDevice.default(for: .audio), let input = try? AVCaptureDeviceInput(device: mic),
           multi.canAddInput(input) {
            multi.addInput(input)
            audioOut.setSampleBufferDelegate(self, queue: queue)
            if multi.canAddOutput(audioOut) { multi.addOutput(audioOut) }
        }
        multi.commitConfiguration()
        multi.startRunning()
        DispatchQueue.main.async { self.zoomLabels = [1]; self.zoom = 1 }
    }

    private func addAudio(_ s: AVCaptureSession) {
        guard let mic = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: mic), s.canAddInput(input) else { return }
        s.addInput(input)
        audioOut.setSampleBufferDelegate(self, queue: queue)
        if s.canAddOutput(audioOut) { s.addOutput(audioOut) }
    }

    private func applyRotation() {
        // Orientation is fixed for the length of a recording or panorama.
        guard !wantsRecording, !panoActive, cfg.mode != .dual,
              let angle = rotation?.videoRotationAngleForHorizonLevelCapture else { return }
        for out in [videoOut as AVCaptureOutput, photoOut] {
            guard let c = out.connection(with: .video) else { continue }
            if c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
            if c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = false
            }
        }
        if let c = videoOut.connection(with: .video), c.isVideoStabilizationSupported {
            c.preferredVideoStabilizationMode = cfg.mode == .video && cfg.actionMode ? .cinematicExtendedEnhanced
                : cfg.mode == .video ? .standard : .off
        }
    }

    private func publishCapabilities(_ d: AVCaptureDevice) {
        let m = d.displayVideoZoomFactorMultiplier
        var zooms = ([d.minAvailableVideoZoomFactor] + d.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat(truncating: $0) })
            .map { ($0 * m * 10).rounded() / 10 }
        for z in [1, 2] as [CGFloat] where !zooms.contains(z) { zooms.append(z) }
        DispatchQueue.main.async {
            self.zoomLabels = zooms.sorted()
            self.locked = false
        }
    }

    // MARK: - Controls

    private func addCameraControls(_ d: AVCaptureDevice) {
        guard session.supportsControls else { return }
        session.beginConfiguration()
        session.controls.forEach { session.removeControl($0) }
        for control in [AVCaptureSystemZoomSlider(device: d), AVCaptureSystemExposureBiasSlider(device: d)]
        where session.canAddControl(control) {
            session.addControl(control)
        }
        session.setControlsDelegate(self, queue: queue)
        session.commitConfiguration()
    }

    private func setDisplayZoom(_ z: CGFloat, on d: AVCaptureDevice) {
        guard (try? d.lockForConfiguration()) != nil else { return }
        let factor = z / d.displayVideoZoomFactorMultiplier
        let value = min(max(factor, d.minAvailableVideoZoomFactor), min(d.maxAvailableVideoZoomFactor, 40))
        d.videoZoomFactor = value
        d.unlockForConfiguration()
        let shown = value * d.displayVideoZoomFactorMultiplier
        DispatchQueue.main.async { self.zoom = shown }
    }

    func setZoom(_ z: CGFloat) {
        queue.async { if self.cfg.mode != .dual, let d = self.device { self.setDisplayZoom(z, on: d) } }
    }

    private func applyExposure() {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        d.setExposureTargetBias(min(max(cfg.exposure, d.minExposureTargetBias), d.maxExposureTargetBias))
        d.unlockForConfiguration()
    }

    /// Tap to focus; long press locks focus and exposure. `point` is 0...1 in the upright picture.
    func focus(_ point: CGPoint, lock: Bool) {
        queue.async {
            guard let d = self.device, self.cfg.mode != .dual, (try? d.lockForConfiguration()) != nil else { return }
            var p = point
            if self.cfg.front && self.cfg.mirrorFront { p.x = 1 - p.x }
            // Convert from upright coordinates to sensor (landscape) coordinates.
            switch Int(self.videoOut.connection(with: .video)?.videoRotationAngle ?? 90) {
            case 90: p = CGPoint(x: p.y, y: 1 - p.x)
            case 180: p = CGPoint(x: 1 - p.x, y: 1 - p.y)
            case 270: p = CGPoint(x: 1 - p.y, y: p.x)
            default: break
            }
            if d.isFocusPointOfInterestSupported {
                d.focusPointOfInterest = p
                let mode: AVCaptureDevice.FocusMode = lock ? .autoFocus : .continuousAutoFocus
                if d.isFocusModeSupported(mode) { d.focusMode = mode }
            }
            if d.isExposurePointOfInterestSupported {
                d.exposurePointOfInterest = p
                let mode: AVCaptureDevice.ExposureMode = lock ? .autoExpose : .continuousAutoExposure
                if d.isExposureModeSupported(mode) { d.exposureMode = mode }
            }
            d.unlockForConfiguration()
            DispatchQueue.main.async { self.locked = lock }
        }
    }

    // MARK: - Shutter

    func shutter() {
        guard Cover.image != nil else { say("The cover image is missing. Capture is disabled."); return }
        if recording || busy && settings.mode == .pano {
            queue.async { self.cfg.mode == .pano ? self.endPano() : self.endRecording() }
            return
        }
        guard !busy, countdown == 0 else { return }
        tick(settings.timer)
    }

    private func tick(_ remaining: Int) {
        countdown = remaining
        if remaining > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.tick(remaining - 1) }
            return
        }
        lit = settings.usesScreenLight
        let still = settings.mode == .photo || settings.mode == .pano
        if lit, still { busy = true }
        // Stills wait for the exposure to settle under the new light. Video starts at once.
        queue.asyncAfter(deadline: .now() + (lit && still ? 0.7 : 0)) {
            guard self.session.isRunning else { self.setBusy(false); return }
            switch self.cfg.mode {
            case .photo: self.cfg.night ? self.beginNight() : self.takePhoto()
            case .pano: self.beginPano()
            default: self.beginRecording()
            }
        }
    }

    private var currentLocation: CLLocation? { cfg.saveLocation ? location.location : nil }

    private func takePhoto() {
        guard photoOut.connection(with: .video) != nil else { setBusy(false); return }
        setBusy(true)
        let s = AVCapturePhotoSettings()          // processed output only, never RAW
        if photoOut.supportedFlashModes.contains(.on) {
            s.flashMode = cfg.usesScreenLight ? .off : cfg.flash == .on ? .on : cfg.flash == .off ? .off : .auto
        }
        s.photoQualityPrioritization = .quality
        s.maxPhotoDimensions = photoOut.maxPhotoDimensions   // the most this camera offers
        photoOut.capturePhoto(with: s, delegate: self)
    }

    private func cropped(_ image: CIImage) -> CIImage {
        let e = image.extent
        let long = max(e.width, e.height), short = min(e.width, e.height)
        var w = e.width, h = e.height
        switch cfg.aspect {
        case .fourThree: return image
        case .square: w = short; h = short
        case .wide:
            let narrow = long * 9 / 16
            if e.width < e.height { w = narrow } else { h = narrow }
        }
        return image.cropped(to: CGRect(x: e.midX - w / 2, y: e.midY - h / 2, width: w, height: h).integral)
    }

    private func saveStill(_ image: CIImage) {
        setLit(false)
        let at = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        guard let data = Library.encode(at, context: context) else {
            setBusy(false); say("Could not encode photo"); return
        }
        Library.save(photo: data, location: currentLocation) { ok in
            self.setBusy(false); self.say(ok ? "Saved" : "Save failed. Check Photos access.")
        }
    }

    // MARK: - Recording

    private func beginRecording() {
        wantsRecording = true
        lapseStart = .invalid; lapseLast = .invalid; lapseIndex = 0
        darkFrames = 0; torchDecided = cfg.flash != .auto
        if cfg.flash == .on { setTorch(true) }
        DispatchQueue.main.async { self.recording = true }
    }

    private func endRecording() {
        wantsRecording = false
        setTorch(false)
        setLit(false)
        let finished = recorder
        recorder = nil
        DispatchQueue.main.async { self.recording = false; self.busy = true }
        let place = currentLocation
        guard let finished else { setBusy(false); return }
        finished.finish { url in
            guard let url else { self.setBusy(false); self.say("Recording failed"); return }
            Library.save(video: url, location: place) { ok in
                self.setBusy(false); self.say(ok ? "Saved" : "Save failed. Check Photos access.")
            }
        }
        queue.async { self.applyRotation() }
    }

    /// Flash on Auto: turns the light on once the scene has been too dark for about a quarter second,
    /// then leaves it on, because the light itself makes the scene look bright enough.
    private func autoTorch() {
        guard !torchDecided, let d = device else { return }
        let dark = d.iso >= d.activeFormat.maxISO * 0.7 || d.exposureTargetOffset < -1
        darkFrames = dark ? darkFrames + 1 : 0
        if darkFrames >= max(8, (spec?.fps ?? 30) / 4) {
            torchDecided = true
            setTorch(true)
        }
    }

    private func setTorch(_ on: Bool) {
        guard let d = device, d.hasTorch, (try? d.lockForConfiguration()) != nil else { return }
        d.torchMode = on ? .on : .off
        d.unlockForConfiguration()
    }

    private func record(_ buffer: CVPixelBuffer, at time: CMTime) {
        if recorder == nil {
            do {
                recorder = try MovieRecorder(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                                             withAudio: cfg.mode != .timeLapse)
            } catch {
                say("This format cannot be recorded"); endRecording(); return
            }
        }
        guard cfg.mode == .timeLapse else { recorder?.append(buffer, at: time); return }
        if !lapseStart.isValid { lapseStart = time }
        // Capture interval grows with length: 0.5 s up to 10 min, then doubles.
        let elapsed = CMTimeGetSeconds(time - lapseStart)
        let interval = elapsed < 600 ? 0.5 : elapsed < 1200 ? 1.0 : elapsed < 2400 ? 2.0 : 4.0
        if !lapseLast.isValid || CMTimeGetSeconds(time - lapseLast) >= interval,
           recorder?.append(buffer, at: CMTime(value: lapseIndex, timescale: 30)) == true {
            lapseLast = time
            lapseIndex += 1
        }
    }

    // MARK: - Live Photo (Beta)

    private func feedLive(_ image: CIImage, at time: CMTime) {
        let e = image.extent
        let scale = 1440 / max(e.width, e.height)
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let w = Int(small.extent.width) & ~1, h = Int(small.extent.height) & ~1
        guard let b = livePool.buffer(width: w, height: h, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) else { return }
        context.render(small, to: b)
        liveRing.append((b, time))
        let keepFrom = (livePending?.shot ?? time) - CMTime(seconds: 1.5, preferredTimescale: 600)
        liveRing.removeAll { $0.1 < keepFrom }
        if let p = livePending, CMTimeGetSeconds(time - p.shot) >= 1.5 { writeLive(p) }
    }

    private func writeLive(_ p: (data: Data, id: String, shot: CMTime, location: CLLocation?)) {
        livePending = nil
        let frames = liveRing
        liveRing = []
        guard let first = frames.first else { setBusy(false); return }
        let item = AVMutableMetadataItem()
        item.keySpace = .quickTimeMetadata
        item.key = "com.apple.quicktime.content.identifier" as NSString
        item.value = p.id as NSString
        item.dataType = "com.apple.metadata.datatype.UTF-8"
        let still = CMTimeMaximum(p.shot - first.1, .zero)
        guard let movie = try? MovieRecorder(width: CVPixelBufferGetWidth(first.0), height: CVPixelBufferGetHeight(first.0),
                                             withAudio: false,
                                             metadata: [item], stillTime: still) else { setBusy(false); return }
        for (buffer, time) in frames {
            var waits = 0
            while !movie.isReady && waits < 200 { usleep(2000); waits += 1 }
            movie.append(buffer, at: time - first.1)
        }
        movie.finish { url in
            Library.save(photo: p.data, paired: url, location: p.location) { ok in
                self.setBusy(false); self.say(ok ? "Saved" : "Save failed")
            }
        }
    }

    // MARK: - Night (Beta): average many already-covered frames

    private func beginNight() {
        setBusy(true)
        nightSum = nil; nightCount = 0; nightTarget = 30
        say("Hold still")
    }

    private func feedNight(_ image: CIImage) {
        nightCount += 1
        if let sum = nightSum {
            // Running average, rendered each step so the filter chain stays short.
            let mix = image.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputImageKey: sum, kCIInputTargetImageKey: image,
                kCIInputTimeKey: 1.0 / Double(nightCount)])
            if let cg = context.createCGImage(mix, from: image.extent) { nightSum = CIImage(cgImage: cg) }
        } else if let cg = context.createCGImage(image, from: image.extent) {
            nightSum = CIImage(cgImage: cg)
        }
        if nightCount >= nightTarget, let result = nightSum {
            nightTarget = 0; nightSum = nil
            saveStill(cropped(result.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.5])))
        }
    }

    // MARK: - Panorama (Beta): sweep left to right

    private func beginPano() {
        setBusy(true)
        panoStrips = []; panoPrevious = nil; panoWidth = 0; panoActive = true
        say("Move slowly to the right, then tap the shutter")
    }

    private func feedPano(raw: CIImage, covered: CIImage) {
        guard let previous = panoPrevious else {
            keepStrip(covered.cropped(to: CGRect(x: 0, y: 0, width: raw.extent.width / 2, height: raw.extent.height)))
            panoPrevious = raw
            return
        }
        // Motion is measured on the camera frame; only covered pixels are kept.
        let request = VNTranslationalImageRegistrationRequest(targetedCIImage: raw, options: [:])
        try? VNImageRequestHandler(ciImage: previous, options: [:]).perform([request])
        guard let shift = (request.results?.first as? VNImageTranslationAlignmentObservation)?.alignmentTransform.tx else { return }
        let step = abs(shift).rounded()
        guard step >= 24, step < raw.extent.width / 3 else { return }
        keepStrip(covered.cropped(to: CGRect(x: raw.extent.midX - step / 2, y: 0, width: step, height: raw.extent.height)))
        panoPrevious = raw
        if panoWidth > 16000 { endPano() }
    }

    private func keepStrip(_ strip: CIImage) {
        guard let cg = context.createCGImage(strip, from: strip.extent) else { return }
        panoStrips.append(CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: panoWidth, y: 0)))
        panoWidth += CGFloat(cg.width)
    }

    private func endPano() {
        panoActive = false
        guard let first = panoStrips.first else { setBusy(false); return }
        let joined = panoStrips.dropFirst().reduce(first) { $1.composited(over: $0) }
        panoStrips = []; panoPrevious = nil
        saveStill(joined)
    }

    // MARK: - Helpers

    private func say(_ text: String) {
        DispatchQueue.main.async {
            self.message = text
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if self.message == text { self.message = "" } }
        }
    }

    private func setBusy(_ value: Bool) {
        DispatchQueue.main.async {
            self.busy = value
            if !value, !self.recording { self.lit = false }
        }
    }

    private func setLit(_ value: Bool) { DispatchQueue.main.async { self.lit = value } }
}

// MARK: - Frames

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOut {
            if wantsRecording { recorder?.appendAudio(sample) }
            return
        }
        guard let source = CMSampleBufferGetImageBuffer(sample) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        let raw = CIImage(cvPixelBuffer: source)
        let fps = spec?.fps ?? 30
        let styled = FaceOverlay.apply(cfg.style, to: raw)

        if output === frontOut {
            frontImage = nil
            guard let covered = frontOverlay.process(styled, at: CMTimeGetSeconds(time), every: 2) else { return }
            let small = covered.transformed(by: CGAffineTransform(scaleX: 0.3, y: 0.3))
            if let b = pipPool.buffer(width: Int(small.extent.width), height: Int(small.extent.height), format: kCVPixelFormatType_32BGRA) {
                context.render(small, to: b)
                frontImage = CIImage(cvPixelBuffer: b)
            }
            return
        }

        let hints = abs(CMTimeGetSeconds(time) - cameraFaces.time) < 0.12 ? cameraFaces.boxes : []
        // If detection or rendering fails, the frame is dropped. The original is never used instead.
        guard var covered = overlay.process(styled, at: CMTimeGetSeconds(time), every: fps / 30,
                                        hints: hints) else { return }
        if cfg.mode == .dual, let pip = frontImage {
            covered = pip.transformed(by: CGAffineTransform(translationX: 32, y: covered.extent.height - pip.extent.height - 32))
                .composited(over: covered)
        }
        guard let buffer = pool.buffer(width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source), format: pixelFormat, limit: 16)
        else { return }
        CVBufferPropagateAttachments(source, buffer)   // colour tags only, no pixels
        context.render(covered, to: buffer)
        let result = CIImage(cvPixelBuffer: buffer)
        lastTime = time
        frameSize = raw.extent.size

        if wantsRecording { autoTorch(); record(buffer, at: time) }
        if cfg.mode == .photo {
            if cfg.livePhoto { feedLive(result, at: time) }
            if nightTarget > 0 { feedNight(result) }
        }
        if panoActive { feedPano(raw: raw, covered: result) }

        // The screen only needs 30 fps, whatever the recording rate.
        if abs(CMTimeGetSeconds(time - lastPreview)) < 0.032 { return }
        lastPreview = time
        var preview = result
        if cfg.front && cfg.mode != .dual {
            // The preview is mirrored like a selfie camera.
            preview = preview.transformed(by: CGAffineTransform(scaleX: -1, y: 1))
            preview = preview.transformed(by: CGAffineTransform(translationX: -preview.extent.minX, y: 0))
        }
        onFrame?(cfg.mode == .photo ? cropped(preview) : preview)
    }
}

extension CameraEngine: AVCapturePhotoCaptureDelegate {
    /// The picture has been taken; only processing is left, so the screen light can go off.
    func photoOutput(_ output: AVCapturePhotoOutput, didCapturePhotoFor settings: AVCaptureResolvedPhotoSettings) {
        queue.async {
            // A Live Photo keeps filming for a moment after the still.
            if !self.cfg.livePhoto { self.setLit(false) }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        queue.async {
            // Held in memory only. A new file is encoded from the covered picture, so no
            // original thumbnail, depth map or metadata is carried over.
            guard error == nil, let data = photo.fileDataRepresentation(),
                  let original = CIImage(data: data, options: [.applyOrientationProperty: true]),
                  var image = self.stillOverlay.processStill(FaceOverlay.apply(self.cfg.style, to: original),
                                                                live: self.overlay.liveBoxes(in: self.frameSize))
            else { self.setBusy(false); self.say("Photo failed. Nothing was saved."); return }
            if self.cfg.front && self.cfg.mirrorFront {
                image = image.transformed(by: CGAffineTransform(scaleX: -1, y: 1))
            }
            image = self.cropped(image)
            guard self.cfg.livePhoto else { self.saveStill(image); return }
            let id = UUID().uuidString
            let moved = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            guard let still = Library.encode(moved, context: self.context, liveID: id)
            else { self.setBusy(false); return }
            self.livePending = (still, id, self.lastTime, self.currentLocation)
        }
    }
}

extension CameraEngine: AVCaptureMetadataOutputObjectsDelegate {
    /// Faces found by the camera hardware, used as a second opinion by FaceOverlay.
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard output === faceOut, let video = videoOut.connection(with: .video), let first = objects.first else { return }
        let boxes = objects.compactMap { object -> CGRect? in
            // Rotated to match the video frames; 0...1 with the origin at the top left.
            guard let b = videoOut.transformedMetadataObject(for: object, connection: video)?.bounds,
                  b.width > 0, b.height > 0, b.maxX < 1.5, b.maxY < 1.5 else { return nil }
            return CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
        }
        cameraFaces = (boxes, CMTimeGetSeconds(first.time))
    }
}

extension CameraEngine: AVCaptureSessionControlsDelegate {
    func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {}
    func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {}
}
