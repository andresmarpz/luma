import Foundation

struct Tuning: Codable, Equatable {
    var automatic = true
    var mainsHz = 50
    var shutter = 50
    var initialISO = 250
    var grade = Grade()

    var valid: Bool {
        [50, 60].contains(mainsHz) && [30, 50, 60, 100, 125, 250, 500, 1000, 2000].contains(shutter)
            && [100,125,160,200,250,320,400,500,640,800,1000,1250,1600].contains(initialISO)
            && abs(grade.exposure) <= 2 && abs(grade.warmth) <= 50 && abs(grade.tint) <= 50
            && abs(grade.contrast) <= 50 && (-100...50).contains(grade.highlights)
            && abs(grade.shadows) <= 50 && abs(grade.blacks) <= 20
            && (-50...100).contains(grade.vibrance) && (-100...60).contains(grade.saturation)
            && (0...50).contains(grade.detail) && (0...100).contains(grade.blurAmount)
    }

    func apply(to camera: Hardware) throws {
        let state = try camera.read()
        let hz = mainsHz == 50 ? 1 : 2
        if state["antiFlicker"] != hz { try camera.set("antiFlicker", hz) }
        if state["mode"] != 1 { try camera.set("mode", 1) }
        let manual = try camera.read()
        if abs((manual["shutter"] ?? 0) - shutter) > 1 { try camera.set("shutter", shutter) }
        if manual["iso"] != initialISO { try camera.set("iso", initialISO) }
        let actual = try camera.read()
        Diagnostics.write("profile: antiFlicker=\(actual["antiFlicker"] ?? -1) shutter=\(actual["shutter"] ?? 0) ISO=\(actual["iso"] ?? 0)")
    }
}

// Watch the directory so editors can replace the file atomically.
final class TuningFile {
    static let location = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Luma/settings.json")
    private let url: URL
    private var watcher: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    private(set) var current: Tuning
    var changed: ((Tuning, Tuning) -> Void)?

    init(_ initial: Tuning, url: URL = location) {
        current = initial
        self.url = url
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: url.path) { reload() } else { save(initial) }
            let fd = open(dir.path, O_EVTONLY)
            guard fd >= 0 else { Diagnostics.write("settings: cannot watch directory"); return }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename], queue: .main)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in
                self?.pending?.cancel()
                let work = DispatchWorkItem { [weak self] in self?.reload() }
                self?.pending = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
            }
            watcher = source
            source.resume()
        } catch { Diagnostics.write("settings: directory unavailable") }
    }

    deinit { watcher?.cancel() }

    func save(_ next: Tuning) {
        guard next.valid else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(next).write(to: url, options: .atomic)
            current = next
        } catch { Diagnostics.write("settings: write failed") }
    }

    private func reload() {
        guard let data = try? Data(contentsOf: url),
            let next = try? JSONDecoder().decode(Tuning.self, from: data), next.valid
        else { Diagnostics.write("settings: invalid file, keeping previous values"); return }
        guard next != current else { return }
        let previous = current
        current = next
        Diagnostics.write("settings: loaded")
        changed?(previous, next)
    }
}