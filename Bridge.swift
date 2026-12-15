import AVFoundation
import AppKit
import CoreImage
import ServiceManagement
import SystemExtensions

private let runningVersion: String = {
    let info = Bundle.main.infoDictionary
    let version = info?["CFBundleShortVersionString"] as? String ?? "dev"
    let build = info?["CFBundleVersion"] as? String ?? "local"
    return "\(version) (build \(build))"
}()
private let studio = Studio()
let activation = Activation()
private var receive: FrameCallback?
private var sequence: UInt64 = 0
private var snapPreview: (renderer: Renderer, source: CVPixelBuffer, reading: Reading)?
private let isSnap = CommandLine.arguments.contains("--snap")
private let snapLive = ProcessInfo.processInfo.environment["LUMA_SNAP_LIVE"] == "1"
private var virtualCameraInstalled = false

private func refreshSystemState() {
    virtualCameraInstalled = Publisher.installed
    LoginItem.refresh()
}
public typealias FrameCallback =
    @convention(c) (Int, UnsafeRawPointer?, Int, UInt64) -> Void

@_cdecl("luma_setup")
public func setup(_ callback: @escaping FrameCallback) {
    let mode = isSnap ? "snapshot" : "desktop"
    Diagnostics.write("launch Luma \(runningVersion) \(mode) \(ProcessInfo.processInfo.operatingSystemVersionString)")
    receive = callback
    _ = studio
    refreshSystemState()
    if !isSnap {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in refreshSystemState() }
    }
    if isSnap, let path = ProcessInfo.processInfo.environment["LUMA_PREVIEW"],
        let image = CIImage(contentsOf: URL(fileURLWithPath: path)), let renderer = try? Renderer(),
        let src = try? renderer.prepare(image)
    {
        let reading = Meter().measure(src, time: 1)
        snapPreview = (renderer, src, reading)
        studio.result = try? renderer.render(src, studio.grade, reading)
        studio.status = "Still preview"
        present(src, studio.result)
    }
}

private func drawSnapPreview() {
    guard let snap = snapPreview, let result = try? snap.renderer.render(snap.source, studio.grade, snap.reading) else { return }
    studio.result = result
    present(snap.source, result)
}

func present(_ a: CVPixelBuffer?, _ b: CVPixelBuffer?) {
    sequence &+= 1
    for (index, pixel) in [a, b].enumerated() {
        guard let pixel else { receive?(index, nil, 0, sequence); continue }
        guard CVPixelBufferGetWidth(pixel) == 1920, CVPixelBufferGetHeight(pixel) == 1080,
            CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA,
            CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { continue }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        receive?(index, CVPixelBufferGetBaseAddress(pixel), CVPixelBufferGetBytesPerRow(pixel), sequence)
    }
}

@_cdecl("luma_state")
public func snapshot() -> UnsafeMutablePointer<CChar>? {
    var live = studio.live
    var publish = studio.publish
    var status = studio.status
    var streamStatus = studio.streamStatus
    var fps = studio.fps
    if isSnap && snapLive && studio.result != nil {
        live = true
        publish = true
        status = "Connected"
        streamStatus = "Sending 1080p video"
        fps = 30
    }
    let values: [String: Any] = [
        "version": runningVersion, "live": live, "status": status,
        "publish": publish, "streamStatus": streamStatus,
        "hasFrame": studio.result != nil, "fps": fps,
        "profile": studio.profile.index, "edited": !studio.grade.matchesProfile(studio.profile.grade),
        "mainsHz": studio.mainsHz, "startCamera": studio.startCamera, "paneOpen": studio.paneOpen,
        "loginItem": LoginItem.enabled, "loginItemMessage": LoginItem.message,
        "hardware": studio.hardware, "hardwareError": studio.hardwareError,
        "virtualCamera": Publisher.name, "virtualCameraInstalled": virtualCameraInstalled,
        "bundled": activation.bundled, "activation": activation.message, "activationError": activation.failed,
        "grade": ((try? JSONSerialization.jsonObject(with: JSONEncoder().encode(studio.grade))) as? [String: Any] ?? [:])
            .merging(["portrait": studio.grade.blurAmount, "skin": studio.grade.skinAmount]) { _, value in value },
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: values) else { return nil }
    return strdup(String(decoding: data, as: UTF8.self))
}

@_cdecl("luma_free")
public func releaseString(_ p: UnsafeMutablePointer<CChar>) { free(p) }

@_cdecl("luma_command")
public func command(_ raw: UnsafePointer<CChar>, _ value: Double) {
    let key = String(cString: raw)
    if isSnap && ["live", "photo", "reveal", "install", "loginItem"].contains(key) { return }
    var redraw = false
    switch key {
    case "live": studio.select(live: value != 0)
    case "photo": DispatchQueue.main.async { studio.loadImage() }
    case "reveal":
        DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([TuningFile.location]) }
    case "system.refresh": refreshSystemState()
    case "install":
        DispatchQueue.main.async {
            if activation.bundled {
                activation.install()
            } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.obsproject.obs-studio") {
                NSWorkspace.shared.openApplication(at: url, configuration: .init())
            }
        }
    case "loginItem":
        LoginItem.set(value != 0)
    case "startCamera": studio.setStartCamera(value != 0)
    case "paneOpen": studio.setPaneOpen(value != 0)
    case "profile":
        studio.setProfile(Int(value.rounded()))
        redraw = true
    case "mainsHz": studio.setMainsHz(Int(value.rounded()))
    case "hw.autoWhiteBalance": studio.setHardware("autoWhiteBalance", value != 0 ? 1 : 0)
    case "hw.whiteBalance": studio.setHardware("whiteBalance", Int(value.rounded()))
    case "grade.portrait":
        studio.grade.portrait = min(100, max(0, value))
        redraw = true
    case "grade.skin":
        studio.grade.skin = min(100, max(0, value))
        redraw = true
    case "grade.adaptive":
        studio.grade.adaptive = value != 0
        redraw = true
    case "grade.evenLight":
        studio.grade.evenLight = value != 0
        redraw = true
    default:
        if key.hasPrefix("grade.") {
            let paths: [String: WritableKeyPath<Grade, Double>] = [
                "exposure": \.exposure, "warmth": \.warmth, "contrast": \.contrast,
                "highlights": \.highlights, "shadows": \.shadows, "vibrance": \.vibrance,
            ]
            if let path = paths[String(key.dropFirst(6))] {
                studio.grade[keyPath: path] = value
                redraw = true
            }
        }
    }
    if redraw && snapPreview != nil { drawSnapPreview() }
}

enum LoginItem {
    static var enabled = false
    static var message = ""

    private static func status() -> (Bool, String) {
        switch SMAppService.mainApp.status {
        case .enabled: return (true, "")
        case .requiresApproval: return (false, "Allow Luma in Login Items & Extensions.")
        default: return (false, "")
        }
    }

    static func refresh() {
        (enabled, message) = status()
    }

    static func set(_ on: Bool) {
        var failure = ""
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            failure = "Open at login failed: \(error.localizedDescription)"
            Diagnostics.write("login item: \(error.localizedDescription)")
        }
        (enabled, message) = status()
        if !failure.isEmpty { message = failure }
    }
}

final class Activation: NSObject, OSSystemExtensionRequestDelegate {
    let id = "com.andresmarpz.Luma.Camera"
    var message = ""
    var failed = false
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
        failed = false
        message = "Setting up Luma Virtual Camera…"
        Diagnostics.write("activation: requesting Luma Virtual Camera")
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: id, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }
    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        message = "Allow Luma Virtual Camera in Camera Extensions."
        Diagnostics.write("activation: approval needed in System Settings")
        refreshSystemState()
    }
    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        pending = false
        failed = true
        message = "Luma Virtual Camera setup failed: \(error.localizedDescription)"
        Diagnostics.write("activation failed: \(error.localizedDescription)")
        refreshSystemState()
    }
    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result)
    {
        pending = false
        if result == .completed {
            message = ""
            failed = false
            Diagnostics.write("activation: completed")
        } else {
            failed = false
            message = "Restart Luma to finish setting up the virtual camera."
            Diagnostics.write("activation: restart required")
        }
        refreshSystemState()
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
        let symbol = studio.live ? "camera.fill" : "camera.aperture"
        item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Luma")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let open = menu.addItem(withTitle: "Open Luma", action: #selector(performAction(_:)), keyEquivalent: "")
        open.tag = 0
        open.target = self
        let power = menu.addItem(
            withTitle: studio.live ? "Camera: On" : "Camera: Off",
            action: #selector(performAction(_:)), keyEquivalent: "")
        power.tag = 1
        power.target = self
        power.state = studio.live ? .on : .off
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "Quit Luma", action: #selector(performAction(_:)), keyEquivalent: "")
        quit.tag = 2
        quit.target = self
    }

    @objc private func performAction(_ item: NSMenuItem) {
        switch item.tag {
        case 1: studio.select(live: !studio.live)
        case 2: callback?(1)
        default: callback?(0)
        }
    }
}

@_cdecl("luma_menu")
public func installMenu(_ callback: @escaping @convention(c) (Int32) -> Void) {
    menu.install(callback)
    if studio.startCamera { studio.select(live: true) }
}
func updateMenu() { menu.update() }
