import CoreVideo
import Foundation

struct Histogram {
    var bins = [Double](repeating: 0, count: 96)
    var hot = 0.0
    init() {}
    init(_ pixel: CVPixelBuffer) {
        guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        guard let p = CVPixelBufferGetBaseAddress(pixel)?.assumingMemoryBound(to: UInt8.self) else { return }
        let row = CVPixelBufferGetBytesPerRow(pixel)
        var count = 0.0
        for y in stride(from: 3, to: CVPixelBufferGetHeight(pixel), by: 8) {
            for x in stride(from: 3, to: CVPixelBufferGetWidth(pixel), by: 8) {
                let i = y * row + x * 4
                let b = Int(p[i])
                let g = Int(p[i + 1])
                let r = Int(p[i + 2])
                let level = (54 * r + 183 * g + 19 * b) >> 8
                bins[(level * 96) >> 8] += 1
                if max(r, g, b) >= 250 { hot += 1 }
                count += 1
            }
        }
        hot /= max(count, 1)
        let peak = max(1, bins.max() ?? 0)
        bins = bins.map { sqrt($0 / peak) }
    }
}
