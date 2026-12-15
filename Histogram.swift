import SwiftUI
import CoreVideo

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
                let i = y*row + x*4
                let b = Int(p[i]), g = Int(p[i+1]), r = Int(p[i+2])
                let level = (54*r + 183*g + 19*b) >> 8
                bins[(level*96) >> 8] += 1
                if max(r,g,b) >= 250 { hot += 1 }
                count += 1
            }
        }
        hot /= max(count,1)
        let peak = max(1,bins.max() ?? 0)
        bins = bins.map { sqrt($0/peak) }
    }
}

struct Scope: View {
    let histogram: Histogram
    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text("Source histogram").font(.callout)
                Spacer()
                Text(String(format:"%.1f%% near clip", histogram.hot*100)).monospacedDigit()
                    .foregroundStyle(histogram.hot > 0.05 ? Color.orange : Color.secondary)
                    .help("Share of the full image with any color channel at 250 or higher")
            }
            Canvas { c, size in
                let w = size.width/96
                for (i, level) in histogram.bins.enumerated() {
                    let h = size.height*level
                    let rect = CGRect(x:Double(i)*w, y:size.height-h, width:w, height:h)
                    c.fill(Path(rect), with:.color(i >= 93 ? .orange : .white.opacity(0.6)))
                }
            }.frame(height: 40).background(.black.opacity(0.25))
        }
    }
}