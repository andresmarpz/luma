import Foundation
import OSLog

enum Diagnostics {
    static let file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Luma/Luma.log")
    private static let lock = NSLock()
    private static let clock: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let fallback = Logger(subsystem: "com.andresmarpz.Luma", category: "diagnostics")

    static func write(_ event: String) {
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        let line = "\(clock.string(from: Date())) [\(ProcessInfo.processInfo.processIdentifier)] \(event)\n"
        do {
            let directory = file.deletingLastPathComponent()
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if let size = try? fm.attributesOfItem(atPath: file.path)[.size] as? Int, size >= 1024 * 1024 {
                let old = directory.appendingPathComponent("Luma.previous.log")
                if fm.fileExists(atPath: old.path) { try fm.removeItem(at: old) }
                try fm.moveItem(at: file, to: old)
            }
            if !fm.fileExists(atPath: file.path) {
                fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
        } catch {
            fallback.error("Log write failed: \(error.localizedDescription); \(event)")
        }
    }
}
