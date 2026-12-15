import AVFoundation
import AppKit
import CoreImage
import SystemExtensions

private let runningVersion: String = {
    let info = Bundle.main.infoDictionary
    let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
    let build = info?["CFBundleVersion"] as? String ?? "local"
    return "\(version) (build \(build))"
}()
private let studio = Studio()
private let presets: [Grade] = [.natural, Grade(), .studio, .night]
let activation = Activation()
private var preview: NSWindow?
private var receive: FrameCallback?
private var sequence: UInt64 = 0
public typealias FrameCallback =
    @convention(c) (Int, UnsafeRawPointer?, Int, UInt64) -> Void

@_cdecl("luma_setup")
public func setup(_ callback: @escaping FrameCallback) {
    let mode = CommandLine.arguments.contains("--snap") ? "snapshot" : "desktop"
    Diagnostics.write("launch Luma \(runningVersion) \(mode) \(ProcessInfo.processInfo.operatingSystemVersionString)")
    receive = callback
    _ = studio
    let args = CommandLine.arguments
    if args.contains("--snap"), let path = ProcessInfo.processInfo.environment["LUMA_PREVIEW"],
        let image = CIImage(contentsOf: URL(fileURLWithPath: path)), let renderer = try? Renderer(),
        let src = try? renderer.prepare(image)
    {
        let reading = Meter().measure(src, time: 1)
        studio.readout = reading
        studio.histogram = Histogram(src)
        studio.source = src
        studio.result = try? renderer.render(src, studio.grade, reading)
        studio.status = "Still preview"
        present(src, studio.result)
    }
}

func present(_ a: CVPixelBuffer?, _ b: CVPixelBuffer?) {
    sequence &+= 1
    for (index, pixel) in [a,b].enumerated() {
        guard let pixel else { receive?(index, nil, 0, sequence); continue }
        guard CVPixelBufferGetWidth(pixel) == 1920, CVPixelBufferGetHeight(pixel) == 1080,
            CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA,
            CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { continue }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        receive?(index, CVPixelBufferGetBaseAddress(pixel), CVPixelBufferGetBytesPerRow(pixel), sequence)
    }
    if let window = preview, window.isVisible {
        window.contentView?.layer?.contents = b.flatMap(previewImage)
    }
}

private func cleanOutput() {
    if preview == nil {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
            styleMask: [.titled, .resizable, .closable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Luma Output"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.contentAspectRatio = NSSize(width: 16, height: 9)
        window.backgroundColor = .black
        window.contentView?.wantsLayer = true
        window.contentView?.layer?.contentsGravity = .resizeAspect
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }
        window.center()
        preview = window
    }
    preview?.contentView?.layer?.contents = studio.result.flatMap(previewImage)
    preview?.makeKeyAndOrderFront(nil)
}

@_cdecl("luma_state")
public func snapshot() -> UnsafeMutablePointer<CChar>? {
    var color = studio.grade
    color.portrait = nil
    color.skin = nil
    let r = studio.readout
    let values: [String: Any] = [
        "version": runningVersion, "capture": studio.captureSummary, "automatic": studio.automatic, "live": studio.live, "status": studio.status, "publish": studio.publish,
        "hardware": studio.hardware, "adjusting": studio.adjusting, "deviceStatus": studio.deviceStatus,
        "savedExposure": studio.savedExposure != nil, "streamStatus": studio.streamStatus,
        "hot": studio.histogram.hot, "bins": studio.histogram.bins,
        "face": r.face != nil, "clipping": r.clipping, "luma": r.luma,
        "ev": studio.grade.adaptive ? r.ev : 0, "fps": studio.fps, "hasFrame": studio.result != nil,
        "bundled": activation.bundled, "activation": activation.message,
        "preset": presets.firstIndex(of: color) ?? -1,
        "grade": ((try? JSONSerialization.jsonObject(with: JSONEncoder().encode(studio.grade))) as? [String: Any] ?? [:])
            .merging(["portrait": studio.grade.blurAmount, "skin": studio.grade.skinAmount]) { _, value in value },
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: values) else { return nil }
    return strdup(String(decoding: data, as: UTF8.self))
}

@_cdecl("luma_free")
public func releaseString(_ p: UnsafeMutablePointer<CChar>) { free(p) }

private var adjustments: [String: DispatchWorkItem] = [:]
@_cdecl("luma_command")
public func command(_ raw: UnsafePointer<CChar>, _ value: Double) {
    let key = String(cString: raw)
    if CommandLine.arguments.contains("--snap") { return }
    switch key {
    case "automatic": studio.automatic = value != 0
    case "live":
        for work in adjustments.values { work.cancel() }
        adjustments.removeAll()
        studio.select(live: value != 0, send: value == 2)
    case "photo": DispatchQueue.main.async { studio.loadImage() }
    case "clean": DispatchQueue.main.async { cleanOutput() }
    case "install": if activation.bundled { activation.install() }
    case "publish": studio.publish = value != 0 && studio.live && studio.result != nil
    case "refresh", "hw.refresh": studio.refresh()
    case "preset":
        if presets.indices.contains(Int(value)) {
            var preset = presets[Int(value)]
            preset.portrait = studio.grade.portrait
            preset.skin = studio.grade.skin
            studio.grade = preset
        }
    case "grade.portrait": studio.grade.portrait = min(100, max(0, value))
    case "grade.skin": studio.grade.skin = min(100, max(0, value))
    case "grade.adaptive": studio.grade.adaptive = value != 0
    case "grade.evenLight": studio.grade.evenLight = value != 0
    default:
        if key.hasPrefix("hw.") {
            let control = String(key.dropFirst(3))
            if ["mode", "iso", "shutter", "ev", "hdr", "daylight", "restore"].contains(control),
                !studio.live || studio.result == nil
            {
                return
            }
            if ["restore", "iso", "shutter", "ev", "mode"].contains(control) { studio.automatic = false }
            if control == "daylight" {
                studio.automatic = false
                studio.refresh("daylight")
                return
            }
            adjustments[control]?.cancel()
            let work = DispatchWorkItem { studio.refresh(control, Int(value.rounded())) }
            adjustments[control] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
        } else if key.hasPrefix("grade.") {
            let paths: [String: WritableKeyPath<Grade, Double>] = [
                "exposure": \.exposure, "warmth": \.warmth, "tint": \.tint, "contrast": \.contrast,
                "highlights": \.highlights, "shadows": \.shadows, "blacks": \.blacks,
                "vibrance": \.vibrance, "saturation": \.saturation, "detail": \.detail,
            ]
            if let path = paths[String(key.dropFirst(6))] { studio.grade[keyPath: path] = value }
        }
    }
}
final class Activation: NSObject, OSSystemExtensionRequestDelegate {
    var message = ""
    let id = "com.andresmarpz.Luma.Camera"
    var bundled: Bool {
        FileManager.default.fileExists(
            atPath: Bundle.main.bundlePath + "/Contents/Library/SystemExtensions/\(id).systemextension")
    }
    private var pending = false

    func installIfNeeded() {
        guard bundled, AVCaptureDevice(uniqueID: Publisher.nativeUID) == nil else { return }
        install()
    }

    func install() {
        guard !pending else { return }
        pending = true
        message = "Setting up Luma Virtual Camera…"
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: id, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }
    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        message = "Allow Luma in System Settings → Login Items & Extensions."
    }
    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        pending = false
        message = error.localizedDescription
    }
    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result)
    {
        pending = false
        message = result == .completed ? "Activated" : "Restart to finish."
    }
    func request(
        _ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction { .replace }
}
private let menu = Menu()
private final class Menu: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var callback: (@convention(c) (Int32) -> Void)?
    func install(_ callback: @escaping @convention(c) (Int32) -> Void) {
        self.callback = callback
        let options = NSMenu()
        options.delegate = self
        item.menu = options
        update()
    }
    func update() {
        let symbol =
            studio.publish ? "dot.radiowaves.left.and.right" : studio.live ? "camera.fill" : "camera.aperture"
        item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Luma")
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(withTitle: "Luma " + runningVersion, action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        for (n, title) in ["Show Luma", studio.live ? "Stop Camera" : "Start Camera", "Clean Output", "Show Logs in Finder", "Quit Luma"]
            .enumerated()
        {
            let action = menu.addItem(withTitle: title, action: #selector(performAction(_:)), keyEquivalent: "")
            action.tag = n
            action.target = self
        }
    }
    @objc private func performAction(_ item: NSMenuItem) {
        switch item.tag {
        case 1: studio.select(live: !studio.live)
        case 2: cleanOutput()
        case 3: NSWorkspace.shared.activateFileViewerSelecting([Diagnostics.file])
        default: callback?(Int32(item.tag))
        }
    }
}

@_cdecl("luma_menu")
public func installMenu(_ callback: @escaping @convention(c) (Int32) -> Void) {
    menu.install(callback)
    // Sending only reaches apps that select OBS Virtual Camera.
    studio.select(live: true, send: true)
}
func updateMenu() { menu.update() }
