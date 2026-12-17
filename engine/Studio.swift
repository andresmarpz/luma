import AppKit
import CoreImage
import UniformTypeIdentifiers

final class Engine {
    private static let display = CGColorSpace(name: CGColorSpace.sRGB)!
    let capture = Capture()
    private let queue = DispatchQueue(label: "Luma.render", qos: .userInteractive)
    private let gate = DispatchSemaphore(value: 2)
    private var renderer: Renderer?
    private var meter = Meter()
    private let publisher = Publisher()
    private let recorder = Recorder()
    private var grade = Grade()
    private var broadcast = false
    private var active = false
    private var still: CIImage?
    private var generation = 0
    private var count = 0
    private var start = 0.0
    private var fps = 0.0
    private var failedFrames = 0
    private var lastFailure = 0.0
    private var captureStatus = "Connected"
    private var rendered = 0
    private var lastSummary = 0.0
    private var cameraTags: [CFString: CFTypeRef]?
    private var lastCaptureCheck = 0.0
    private static let colorKeys = [
        kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey,
        kCVImageBufferGammaLevelKey, kCVImageBufferCGColorSpaceKey,
    ]
    var output: ((Int, CVPixelBuffer, CVPixelBuffer, Reading, Double) -> Void)?
    var message: ((Int, String) -> Void)?
    var stream: ((String) -> Void)?

    init() {
        capture.onFrame = { [weak self] pixel, time in
            guard let self, self.gate.wait(timeout: .now()) == .success else { return }
            self.queue.async {
                defer { self.gate.signal() }
                if self.cameraTags == nil { self.cameraTags = Self.colorTags(of: pixel) }
                // Meeting apps show Link pixels as sRGB. Its BT.709 tag would lift midtones here.
                if self.active { self.draw(CIImage(cvPixelBuffer: pixel, options: [.colorSpace: Self.display]), time: time) }
            }
        }
        capture.onStatus = { [weak self] status in
            Diagnostics.write("capture: " + status)
            self?.queue.async { [weak self] in
                if let self, self.active {
                    self.captureStatus = status
                    self.message?(self.generation, status)
                }
            }
        }
        publisher.onStatus = { [weak self] text in
            Diagnostics.write("output: " + text)
            self?.stream?(text)
        }
    }

    // Touch ~/Library/Application Support/Luma/capture to save the next source and output frames for tuning.
    private func saveRequestedFrames(_ source: CVPixelBuffer, _ output: CVPixelBuffer) {
        let folder = TuningFile.location.deletingLastPathComponent()
        let request = folder.appendingPathComponent("capture")
        guard FileManager.default.fileExists(atPath: request.path) else { return }
        try? FileManager.default.removeItem(at: request)
        for (name, pixel) in [("source", source), ("output", output)] {
            guard let image = previewImage(pixel),
                let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
            else { continue }
            try? png.write(to: folder.appendingPathComponent("\(name).png"))
        }
        Diagnostics.write("saved tuning frames")
    }

    private static func colorTags(of pixel: CVPixelBuffer) -> [CFString: CFTypeRef] {
        var tags = [CFString: CFTypeRef]()
        for key in colorKeys {
            if let value = CVBufferCopyAttachment(pixel, key, nil) { tags[key] = value }
        }
        Diagnostics.write("camera color tags: " + tags.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ", "))
        return tags
    }

    func select(_ id: Int, live: Bool, image: CIImage? = nil) {
        queue.async {
            Diagnostics.write("session \(id): live=\(live) still=\(image != nil)")
            self.failedFrames = 0
            self.rendered = 0
            self.lastSummary = 0
            self.captureStatus = live ? "Connected" : "Still preview"
            self.generation = id
            self.active = live
            self.still = image
            self.meter = Meter()
            self.cameraTags = nil
            self.renderer?.portrait = Portrait()
            self.renderer?.resetHistory()
            self.count = 0
            self.fps = 0
            self.start = 0
            self.broadcast = false
            self.publisher.stop()
            if live { self.capture.start() } else { self.capture.stop() }
            if let image { self.draw(image, time: ProcessInfo.processInfo.systemUptime) }
        }
    }

    func update(_ grade: Grade, publish: Bool) {
        queue.async {
            self.grade = grade
            if self.broadcast && !publish { self.publisher.stop() }
            if publish != self.broadcast { Diagnostics.write("publish=\(publish)") }
            self.broadcast = publish
            if let image = self.still { self.draw(image, time: ProcessInfo.processInfo.systemUptime) }
        }
    }

    private func draw(_ image: CIImage, time: Double) {
        autoreleasepool {
            do {
                if renderer == nil { renderer = try Renderer() }
                guard let renderer else { return }
                let src = try renderer.prepare(image)
                let reading = meter.measure(src, time: time)
                let dst = try renderer.render(src, grade, reading, live: active)
                // Label output like the Link so meeting apps convert both the same way.
                if active, let cameraTags {
                    for key in Self.colorKeys { CVBufferRemoveAttachment(dst, key) }
                    for (key, value) in cameraTags { CVBufferSetAttachment(dst, key, value, .shouldPropagate) }
                }
                if active && broadcast { publisher.send(dst, time: time) }
                if start == 0 { start = time }
                count += 1
                if time - start >= 1 {
                    fps = Double(count - 1) / (time - start)
                    count = 1
                    start = time
                }
                rendered += 1
                if failedFrames > 0 {
                    Diagnostics.write("render recovered after \(failedFrames) failed frames")
                    failedFrames = 0
                    message?(generation, captureStatus)
                }
                if rendered == 1 || (rendered == 60 && active) || time - lastSummary >= 30 {
                    if active { Diagnostics.write(capture.summary) }
                    Diagnostics.write("render input=\(Int(image.extent.width))x\(Int(image.extent.height)) output=\(CVPixelBufferGetWidth(dst))x\(CVPixelBufferGetHeight(dst)) frames=\(rendered) fps=\(Int(fps.rounded())) publishing=\(broadcast)")
                    lastSummary = time
                }
                if active, time - lastCaptureCheck >= 1 {
                    lastCaptureCheck = time
                    saveRequestedFrames(src, dst)
                }
                if active { recorder.record(src, time: time) }
                output?(generation, src, dst, reading, fps)
            } catch {
                failedFrames += 1
                let now = ProcessInfo.processInfo.systemUptime
                if failedFrames == 1 || now - lastFailure >= 5 {
                    lastFailure = now
                    let reason = error.localizedDescription
                    Diagnostics.write("render failed: \(reason) domain=\((error as NSError).domain) code=\((error as NSError).code) input=\(image.extent.size) rendered=\(rendered) consecutive=\(failedFrames) live=\(active) publishing=\(broadcast)")
                    message?(generation, "Render: " + reason)
                }
            }
        }
    }
}

final class Studio {
    private let engine = Engine()
    private let usb = DispatchQueue(label: "Luma.USB")
    private let camera = Hardware()
    private var generation = 0
    var live = false { didSet { updateMenu() } }
    var result: CVPixelBuffer?
    var fps = 0.0
    var status = "Camera off"
    var hardware = [String: Int]()
    var profile: Profile = .daylight
    var mainsHz = 50
    var startCamera = true
    var paneOpen = true
    var hardwareError = ""
    private var hardwareWrites: [String: DispatchWorkItem] = [:]
    private var writes = 0
    var adjusting: Bool { writes > 0 }
    var streamStatus = ""
    private var sendOnFirstFrame = false
    var publish = false {
        didSet {
            updateMenu()
            if publish && !oldValue { activation.installIfNeeded() }
            streamStatus = ""
            engine.update(grade, publish: publish)
        }
    }
    private var settings: TuningFile?
    private var loading = false
    private var needsProfile = false

    private func persist() {
        guard !loading, let settings else { return }
        var next = settings.current
        next.grade = grade
        next.automatic = automatic
        next.profile = profile.rawValue
        next.mainsHz = mainsHz
        next.startCamera = startCamera
        next.paneOpen = paneOpen
        if next != settings.current { settings.save(next) }
    }

    var grade: Grade {
        didSet {
            engine.update(grade, publish: publish)
            persist()
        }
    }
    init() {
        grade = Grade()
        if CommandLine.arguments.contains("--snap") {
            let path = ProcessInfo.processInfo.environment["LUMA_SNAP_SETTINGS"] ?? ""
            if !path.isEmpty,
                let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                let tuning = try? JSONDecoder().decode(Tuning.self, from: data), tuning.valid {
                grade = tuning.grade
                automatic = tuning.automatic
                mainsHz = tuning.mainsHz
                startCamera = tuning.startCamera
                paneOpen = tuning.paneOpen
                profile = Profile.matching(grade) ?? Profile(rawValue: tuning.profile) ?? .daylight
            }
        } else {
            loading = true
            let file = TuningFile(Tuning(automatic: automatic, profile: profile.rawValue, grade: grade, startCamera: startCamera, paneOpen: paneOpen))
            settings = file
            grade = file.current.grade
            automatic = file.current.automatic
            mainsHz = file.current.mainsHz
            startCamera = file.current.startCamera
            paneOpen = file.current.paneOpen
            profile = Profile.matching(grade) ?? Profile(rawValue: file.current.profile) ?? .daylight
            loading = false
            file.changed = { [weak self] old, next in
                guard let self else { return }
                self.loading = true
                var appliedProfile = false
                if old.grade != next.grade {
                    self.grade = next.grade
                    if let stored = Profile(rawValue: next.profile) { self.profile = stored }
                } else if old.profile != next.profile, let picked = Profile(rawValue: next.profile) {
                    self.profile = picked
                    self.grade = self.grade.applyingProfile(picked.grade)
                    appliedProfile = true
                }
                if old.automatic != next.automatic {
                    self.automatic = next.automatic
                    self.needsProfile = true
                }
                if old.mainsHz != next.mainsHz {
                    self.mainsHz = next.mainsHz
                    self.needsProfile = true
                }
                if old.startCamera != next.startCamera { self.startCamera = next.startCamera }
                if old.paneOpen != next.paneOpen { self.paneOpen = next.paneOpen }
                if old.shutter != next.shutter || old.initialISO != next.initialISO {
                    self.needsProfile = true
                }
                self.loading = false
                if appliedProfile { self.persist() }
            }
        }
        engine.update(grade, publish: false)
        // A busy window must not retain every frame in the render pool.
        let previewSlot = DispatchSemaphore(value: 1)
        engine.output = { [weak self] id, a, b, reading, fps in
            guard previewSlot.wait(timeout: .now()) == .success else { return }
            DispatchQueue.main.async {
                defer { previewSlot.signal() }
                guard let self, self.generation == id else { return }
                autoreleasepool { present(a, b) }
                self.result = b
                if self.live && self.sendOnFirstFrame {
                    self.sendOnFirstFrame = false
                    self.publish = true
                }
                self.protectHighlights(reading)
                self.fps = fps
            }
        }
        engine.message = { [weak self] id, text in
            DispatchQueue.main.async {
                guard let self, self.generation == id else { return }
                self.status = text
                if text.hasPrefix("Render:") { self.fps = 0 }
                if text.contains("disconnected") || text.contains("capture error") {
                    self.started = false
                    self.needsProfile = true
                    self.sendOnFirstFrame = self.live
                    self.result = nil
                    present(nil, nil)
                    self.publish = false
                }
                if text.contains("ready:") { self.refresh() }
            }
        }
        engine.stream = { [weak self] text in
            DispatchQueue.main.async { self?.streamStatus = text }
        }
        refresh()
    }

    func select(live: Bool, image: CIImage? = nil) {
        needsProfile = live
        sendOnFirstFrame = live
        started = false
        generation += 1
        publish = false
        self.live = live
        status = live ? "Connecting…" : image == nil ? "Camera off" : "Still preview"
        present(nil, nil)
        result = nil
        fps = 0
        engine.select(generation, live: live, image: image)
    }

    func setProfile(_ index: Int) {
        guard let next = Profile(index: index) else { return }
        profile = next
        grade = grade.applyingProfile(next.grade)
    }

    func setStartCamera(_ on: Bool) {
        startCamera = on
        persist()
    }

    func setPaneOpen(_ open: Bool) {
        paneOpen = open
        persist()
    }

    func setHardware(_ key: String, _ value: Int) {
        guard live, result != nil, ["autoWhiteBalance", "whiteBalance"].contains(key) else { return }
        hardware[key] = value
        hardwareWrites[key]?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh(key, value) }
        hardwareWrites[key] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    func setMainsHz(_ hz: Int) {
        guard hz == 50 || hz == 60 else { return }
        mainsHz = hz
        persist()
        started = false
        if live && result != nil {
            needsProfile = false
            refresh("profile")
        } else {
            needsProfile = true
        }
    }

    func loadImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url,
            let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
        else { return }
        let box = image.extent
        let w = min(box.width, box.height * 16 / 9)
        let h = w * 9 / 16
        let crop = CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
        select(
            live: false,
            image: image.cropped(to: crop).transformed(by: .init(translationX: -crop.minX, y: -crop.minY)))
    }

    // Leave sub-second changes to camera AE and the GPU. Only trim sustained residuals.
    private var started = false
    private var lastTrim = 0.0
    private var pendingDirection = 0
    private var pendingSince = 0.0
    var automatic = false {
        didSet {
            persist()
            if !loading { needsProfile = true }
            started = false
        }
    }

    private var lastTrace = 0.0

    private func protectHighlights(_ reading: Reading) {
        guard live else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastTrace >= 0.5 {
            lastTrace = now
            Diagnostics.trace(String(
                format: "ev=%+.2f balance=%+.2f clipping=%.3f luma=%.2f face=%d iso=%d shift=%+.3f,%+.3f",
                reading.ev, reading.balance, reading.clipping, reading.luma,
                reading.face == nil ? 0 : 1, hardware["iso"] ?? 0,
                reading.colorShift.x, reading.colorShift.y))
        }
        guard !adjusting else { return }
        if needsProfile, settings != nil {
            needsProfile = false
            started = false
            refresh("profile")
            return
        }
        if !started {
            started = true
            lastTrim = now
            pendingDirection = 0
            return
        }
        guard reading.face != nil, let mode = hardware["mode"] else {
            pendingDirection = 0
            return
        }
        let direction =
            (reading.clipping > 0.05 || reading.ev < -0.55)
            ? -1 : (reading.clipping < 0.003 && reading.ev > 0.55 ? 1 : 0)
        if pendingDirection != direction {
            pendingDirection = direction
            pendingSince = now
        }
        let severe = reading.clipping > 0.15
        // Move the camera only for sustained offsets. The GPU absorbs head turns and hands.
        guard direction != 0, now - lastTrim > (severe ? 1.0 : 3.0),
            now - pendingSince > (severe ? 0.5 : 2.0)
        else { return }
        if mode == 1, let iso = hardware["iso"] {
            let stops = [100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250, 1600]
            let options = stops.filter { direction > 0 ? $0 > iso : $0 < iso }
            let step = severe ? 2 : 1
            guard !options.isEmpty else { return }
            let index = direction > 0 ? min(step, options.count) - 1 : max(0, options.count - step)
            lastTrim = now
            refresh("iso", options[index])
        } else if mode == 2, let bias = hardware["ev"] {
            let next = max(-150, min(20, bias + direction * (severe ? 60 : 20)))
            if next != bias {
                lastTrim = now
                refresh("ev", next)
            }
        }
    }

    func refresh(_ key: String? = nil, _ value: Int = 0) {
        guard !CommandLine.arguments.contains("--snap") else { return }
        if key != nil { writes += 1 }
        let profile = settings?.current
        usb.async {
            do {
                if let key { Diagnostics.write("USB set \(key)=\(value)") }
                if key == "profile", let profile {
                    try profile.apply(to: self.camera)
                } else if let key {
                    try self.camera.set(key, value)
                }
                let data = try self.camera.read()
                DispatchQueue.main.async {
                    if key != nil { self.writes -= 1 }
                    self.hardwareError = ""
                    self.hardware = data
                }
            } catch {
                let data = key == nil ? nil : try? self.camera.read()
                DispatchQueue.main.async {
                    if key != nil { self.writes -= 1 }
                    Diagnostics.write("USB \(key ?? "refresh"): \(error.localizedDescription)")
                    self.hardwareError = error.localizedDescription
                    self.hardware = data ?? [:]
                }
            }
        }
    }
}
