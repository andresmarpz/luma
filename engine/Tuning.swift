import Foundation

struct Tuning: Codable, Equatable {
    var automatic = false
    var mainsHz = 50
    var shutter = 50
    var initialISO = 250
    var profile = Profile.daylight.rawValue
    var grade = Grade()
    var startCamera = true
    var paneOpen = true

    enum CodingKeys: String, CodingKey {
        case automatic, mainsHz, shutter, initialISO, profile, grade, startCamera, paneOpen
    }

    init(
        automatic: Bool = false, mainsHz: Int = 50, shutter: Int = 50, initialISO: Int = 250,
        profile: String = Profile.daylight.rawValue, grade: Grade = Grade(),
        startCamera: Bool = true, paneOpen: Bool = true
    ) {
        self.automatic = automatic
        self.mainsHz = mainsHz
        self.shutter = shutter
        self.initialISO = initialISO
        self.profile = profile
        self.grade = grade
        self.startCamera = startCamera
        self.paneOpen = paneOpen
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        automatic = try container.decodeIfPresent(Bool.self, forKey: .automatic) ?? false
        mainsHz = try container.decodeIfPresent(Int.self, forKey: .mainsHz) ?? 50
        shutter = try container.decodeIfPresent(Int.self, forKey: .shutter) ?? 50
        initialISO = try container.decodeIfPresent(Int.self, forKey: .initialISO) ?? 250
        profile = try container.decodeIfPresent(String.self, forKey: .profile) ?? Profile.daylight.rawValue
        grade = try container.decodeIfPresent(Grade.self, forKey: .grade) ?? Grade()
        startCamera = try container.decodeIfPresent(Bool.self, forKey: .startCamera) ?? true
        paneOpen = try container.decodeIfPresent(Bool.self, forKey: .paneOpen) ?? true
    }

    var valid: Bool {
        Profile(rawValue: profile) != nil
            && [50, 60].contains(mainsHz) && [30, 50, 60, 100, 125, 250, 500, 1000, 2000].contains(shutter)
            && [100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250, 1600].contains(initialISO)
            && abs(grade.exposure) <= 2 && abs(grade.warmth) <= 50 && abs(grade.tint) <= 50
            && abs(grade.contrast) <= 50 && (-100...50).contains(grade.highlights)
            && abs(grade.shadows) <= 50 && abs(grade.blacks) <= 20
            && (-50...100).contains(grade.vibrance) && (-100...60).contains(grade.saturation)
            && (0...50).contains(grade.detail) && (0...100).contains(grade.blurAmount)
            && (0...100).contains(grade.skinAmount) && (0...100).contains(grade.denoiseAmount)
            && (0...100).contains(grade.fillAmount)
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

// Poll the file so both in-place saves and atomic replacement reload.
final class TuningFile {
    static let location = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Luma/settings.json")
    private let url: URL
    private var timer: DispatchSourceTimer?
    private var stamp: Date?
    private(set) var current: Tuning
    var changed: ((Tuning, Tuning) -> Void)?

    init(_ initial: Tuning, url: URL = location) {
        current = initial
        self.url = url
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: url.path) { reload() } else { save(initial) }
        } catch { Diagnostics.write("settings: directory unavailable") }
        stamp = modified()
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + 0.5, repeating: 0.5)
        source.setEventHandler { [weak self] in
            guard let self, let date = self.modified(), date != self.stamp else { return }
            self.stamp = date
            self.reload()
        }
        timer = source
        source.resume()
    }

    deinit { timer?.cancel() }

    private func modified() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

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
