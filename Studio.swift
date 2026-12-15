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
    private var grade = Grade()
    private var broadcast = false
    private var active = false
    private var still: CIImage?
    private var generation = 0
    private var count = 0
    private var start = 0.0
    private var fps = 0.0
    private var lastScope = 0.0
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
    var scope: ((Int, Histogram) -> Void)?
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
            self.count = 0
            self.lastScope = 0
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
                if !active || time - lastScope > 0.15 {
                    scope?(generation, Histogram(src))
                    lastScope = time
                }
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
    var captureSummary: String { engine.capture.summary }
    private let usb = DispatchQueue(label: "Luma.USB")
    private let camera = Hardware()
    private var generation = 0
    var live = false { didSet { updateMenu() } }
    var source: CVPixelBuffer?
    var result: CVPixelBuffer?
    var histogram = Histogram()
    var fps = 0.0
    var readout = Reading()
    var status = "Camera off"
    var hardware = [String: Int]()
    var savedExposure: [String: Int]?
    private var writes = 0
    var adjusting: Bool { writes > 0 }
    var deviceStatus = "Reading camera…"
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
        if next != settings.current { settings.save(next) }
    }

    var grade: Grade {
        didSet {
            engine.update(grade, publish: publish)
            persist()
        }
    }
    init() {
        grade =
            (try? JSONDecoder().decode(Grade.self, from: UserDefaults.standard.data(forKey: "grade") ?? Data()))
            ?? Grade()
        if CommandLine.arguments.contains("--snap") {
            if let data = try? Data(contentsOf: TuningFile.location),
                let profile = try? JSONDecoder().decode(Tuning.self, from: data), profile.valid {
                grade = profile.grade
                automatic = profile.automatic
            }
        } else {
            let file = TuningFile(Tuning(automatic: automatic, grade: grade))
            settings = file
            grade = file.current.grade
            automatic = file.current.automatic
            file.changed = { [weak self] old, next in
                guard let self else { return }
                self.loading = true
                defer { self.loading = false }
                if old.grade != next.grade { self.grade = next.grade }
                if old.automatic != next.automatic {
                    self.automatic = next.automatic
                    self.needsProfile = next.automatic
                }
                if old.shutter != next.shutter || old.initialISO != next.initialISO || old.mainsHz != next.mainsHz {
                    self.needsProfile = true
                }
            }
        }
        engine.update(grade, publish: false)
        engine.scope = { [weak self] id, h in
            DispatchQueue.main.async { if self?.generation == id { self?.histogram = h } }
        }
        // A busy window must not retain every frame in the render pool.
        let previewSlot = DispatchSemaphore(value: 1)
        engine.output = { [weak self] id, a, b, reading, fps in
            guard previewSlot.wait(timeout: .now()) == .success else { return }
            DispatchQueue.main.async {
                defer { previewSlot.signal() }
                guard let self, self.generation == id else { return }
                autoreleasepool { present(a, b) }
                self.source = a
                self.result = b
                if self.live && self.sendOnFirstFrame {
                    self.sendOnFirstFrame = false
                    self.publish = true
                }
                self.readout = reading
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
                    self.sendOnFirstFrame = false
                    self.result = nil
                    present(nil, nil)
                    self.source = nil
                    self.publish = false
                }
                if text.contains("ready:") { self.refresh() }
            }
        }
        engine.stream = { [weak self] text in
            DispatchQueue.main.async { self?.streamStatus = text }
        }
        if CommandLine.arguments.contains("--snap") {
            do {
                hardware = try camera.read()
                deviceStatus = "Link 2C  ·  USB"
            } catch { deviceStatus = error.localizedDescription }
        } else {
            refresh()
        }
    }

    func select(live: Bool, image: CIImage? = nil, send: Bool = false) {
        needsProfile = live
        sendOnFirstFrame = live && send
        started = false
        generation += 1
        publish = false
        self.live = live
        status = live ? "Connecting…" : image == nil ? "Camera off" : "Still preview"
        present(nil, nil)
        source = nil
        result = nil
        histogram = Histogram()
        readout = Reading()
        fps = 0
        engine.select(generation, live: live, image: image)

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
    var automatic = !UserDefaults.standard.bool(forKey: "manualCamera") {
        didSet {
            persist()
            if automatic && !loading { needsProfile = true }
            started = false
        }
    }

    private func protectHighlights(_ reading: Reading) {
        guard automatic, live, !adjusting else { return }
        let now = ProcessInfo.processInfo.systemUptime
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
            if savedExposure == nil, hardware["mode"] != nil { savedExposure = hardware }
            return
        }
        guard reading.face != nil, let mode = hardware["mode"] else {
            pendingDirection = 0
            return
        }
        let direction =
            (reading.clipping > 0.035 || reading.ev < -0.45)
            ? -1 : (reading.clipping < 0.003 && reading.ev > 0.46 ? 1 : 0)
        if pendingDirection != direction {
            pendingDirection = direction
            pendingSince = now
        }
        let severe = reading.clipping > 0.15
        guard direction != 0, now - lastTrim > (severe ? 0.4 : 0.65),
            now - pendingSince > (severe ? 0.1 : direction < 0 ? 0.16 : 0.45)
        else { return }
        if savedExposure == nil { savedExposure = hardware }
        if mode == 1, let iso = hardware["iso"] {
            let stops = [100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250, 1600]
            let options = stops.filter { direction > 0 ? $0 > iso : $0 < iso }
            let step = severe ? 3 : abs(reading.ev) > 0.85 ? 2 : 1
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
        if key != nil { writes += 1 }
        let profile = settings?.current
        let previous = savedExposure
        usb.async {
            do {
                if let key { Diagnostics.write("USB set \(key)=\(value)") }
                if key == "profile", let profile {
                    let before = try self.camera.read()
                    if previous == nil { DispatchQueue.main.async { self.savedExposure = before } }
                    try profile.apply(to: self.camera)
                } else if key == "daylight" {
                    let snapshot = try self.camera.read()
                    if previous == nil {
                        DispatchQueue.main.async { self.savedExposure = snapshot }
                    }
                    if snapshot["mode"] != 2 { try self.camera.set("mode", 2) }
                    if snapshot["ev"] != -60 { try self.camera.set("ev", -60) }
                    if snapshot["autoWhiteBalance"] == 0 { try self.camera.set("autoWhiteBalance", 1) }
                    if snapshot["autoFocus"] == 0 { try self.camera.set("autoFocus", 1) }
                } else if key == "restore", let previous, let mode = previous["mode"] {
                    if let hz = previous["antiFlicker"] { try self.camera.set("antiFlicker", hz) }
                    try self.camera.set("mode", mode)
                    if mode == 2, let ev = previous["ev"] { try self.camera.set("ev", ev) }
                    if mode == 1 {
                        if let iso = previous["iso"] { try self.camera.set("iso", iso) }
                        if let denominator = previous["shutter"] {
                            let shutter = [30, 50, 60, 100, 125, 250, 500, 1000, 2000].first {
                                abs($0 - denominator) <= 1
                            }
                            try self.camera.set("shutter", shutter ?? denominator)
                        }
                    }
                } else if let key {
                    try self.camera.set(key, value)
                }
                let data = try self.camera.read()
                DispatchQueue.main.async {
                    if key == "restore" { self.savedExposure = nil }
                    if key != nil { self.writes -= 1 }
                    self.hardware = data
                    self.deviceStatus = "Link 2C  ·  USB"
                }
            } catch {
                let data = key == nil ? nil : try? self.camera.read()
                DispatchQueue.main.async {
                    if key != nil { self.writes -= 1 }
                    if key == "daylight" || key == "ev" || key == "iso" { self.automatic = false }
                    Diagnostics.write("USB \(key ?? "refresh"): \(error.localizedDescription)")
                    self.deviceStatus = error.localizedDescription
                    self.hardware = data ?? [:]
                }
            }
        }
    }
}
