import AVFoundation
import CoreImage
import CoreVideo
import Darwin
import Foundation

struct ReplayError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

let posix = Locale(identifier: "en_US_POSIX")

func usage() -> Never {
    FileHandle.standardError.write(
        Data("Usage: replay <input video> [--settings path/to/settings.json] [--out dir]\n".utf8))
    exit(1)
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("replay: \(message)\n".utf8))
    exit(1)
}

// Bridge.swift owns the app entry point; Studio only needs these to link.
final class Activation {
    func installIfNeeded() {}
}
let activation = Activation()
func present(_ source: CVPixelBuffer?, _ output: CVPixelBuffer?) {}
func updateMenu() {}

func copyPixel(_ pixel: CVPixelBuffer, _ adaptor: AVAssetWriterInputPixelBufferAdaptor) -> CVPixelBuffer? {
    guard let pool = adaptor.pixelBufferPool else { return nil }
    var output: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess,
        let output else { return nil }
    guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
    guard CVPixelBufferLockBaseAddress(output, []) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(output, []) }
    guard let source = CVPixelBufferGetBaseAddress(pixel),
        let destination = CVPixelBufferGetBaseAddress(output) else { return nil }
    let rows = min(CVPixelBufferGetHeight(pixel), CVPixelBufferGetHeight(output))
    let sourceRow = CVPixelBufferGetBytesPerRow(pixel)
    let destinationRow = CVPixelBufferGetBytesPerRow(output)
    let bytes = min(sourceRow, destinationRow)
    for row in 0..<rows {
        memcpy(
            destination.advanced(by: row * destinationRow),
            source.advanced(by: row * sourceRow), bytes)
    }
    return output
}

func percentile(_ values: [Double], _ fraction: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let position = fraction * Double(sorted.count - 1)
    let low = Int(position)
    let high = min(low + 1, sorted.count - 1)
    return sorted[low] + (sorted[high] - sorted[low]) * (position - Double(low))
}

var arguments = Array(CommandLine.arguments.dropFirst())
var inputPath: String?
var settingsPath: String?
var outputPath: String?
var index = 0
while index < arguments.count {
    switch arguments[index] {
    case "--settings":
        index += 1
        guard index < arguments.count else { usage() }
        settingsPath = arguments[index]
    case "--out":
        index += 1
        guard index < arguments.count else { usage() }
        outputPath = arguments[index]
    case let argument where argument.hasPrefix("-") || inputPath != nil:
        usage()
    case let argument:
        inputPath = argument
    }
    index += 1
}
guard let inputPath else { usage() }

let input = URL(fileURLWithPath: inputPath)
let settingsURL = settingsPath.map { URL(fileURLWithPath: $0) } ?? TuningFile.location
let folder = outputPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
    ?? input.deletingLastPathComponent().appendingPathComponent(
        input.deletingPathExtension().lastPathComponent + "-replay", isDirectory: true)

var grade = Grade()
var settingsNote = "settings: \(settingsURL.path) (default grade)"
if let data = try? Data(contentsOf: settingsURL),
    let tuning = try? JSONDecoder().decode(Tuning.self, from: data) {
    grade = tuning.grade
    settingsNote = "settings: \(settingsURL.path)"
}
print(settingsNote)

let renderer: Renderer
do {
    renderer = try Renderer()
} catch {
    fail("renderer unavailable: \(error.localizedDescription)")
}

let asset = AVURLAsset(url: input)
guard let track = asset.tracks(withMediaType: .video).first else {
    fail("no video track in \(input.path)")
}
let reader: AVAssetReader
do {
    reader = try AVAssetReader(asset: asset)
} catch {
    fail("cannot read \(input.path): \(error.localizedDescription)")
}
let output = AVAssetReaderTrackOutput(
    track: track,
    outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
output.alwaysCopiesSampleData = false
guard reader.canAdd(output) else { fail("cannot read \(input.path)") }
reader.add(output)
guard reader.startReading() else {
    fail("cannot start reading: \(reader.error?.localizedDescription ?? "unknown error")")
}

do {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
} catch {
    fail("cannot create \(folder.path): \(error.localizedDescription)")
}
let videoURL = folder.appendingPathComponent("output.mp4")
let csvURL = folder.appendingPathComponent("meter.csv")
try? FileManager.default.removeItem(at: videoURL)

let writer: AVAssetWriter
do {
    writer = try AVAssetWriter(outputURL: videoURL, fileType: .mp4)
} catch {
    fail("cannot write \(videoURL.path): \(error.localizedDescription)")
}
let writerInput = AVAssetWriterInput(
    mediaType: .video,
    outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: 1920,
        AVVideoHeightKey: 1080,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 12_000_000],
    ])
writerInput.expectsMediaDataInRealTime = false
let adaptor = AVAssetWriterInputPixelBufferAdaptor(
    assetWriterInput: writerInput,
    sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: 1920,
        kCVPixelBufferHeightKey as String: 1080,
    ])
guard writer.canAdd(writerInput) else { fail("cannot add video input") }
writer.add(writerInput)
guard writer.startWriting() else {
    fail("cannot start writer: \(writer.error?.localizedDescription ?? "unknown error")")
}

// Same sRGB interpretation Engine.draw uses for camera frames.
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let meter = Meter()
var sessionStarted = false
var csv = "t,ev,balance,clipping,luma,face\n"
var events = [(t: Double, ev: Double, face: Bool)]()
var faceFrames = 0

do {
    while let sample = output.copyNextSampleBuffer() {
        try autoreleasepool {
            guard let pixel = CMSampleBufferGetImageBuffer(sample) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let time = pts.seconds
            let image = CIImage(cvPixelBuffer: pixel, options: [.colorSpace: space])
            let src = try renderer.prepare(image)
            let reading = meter.measure(src, time: time)
            let dst = try renderer.render(src, grade, reading, live: true)
            if !sessionStarted {
                writer.startSession(atSourceTime: pts)
                sessionStarted = true
            }
            while !writerInput.isReadyForMoreMediaData {
                guard writer.status == .writing else {
                    throw ReplayError("writer stopped while writing frame at \(time)")
                }
                usleep(1000)
            }
            guard writer.status == .writing else {
                throw ReplayError("writer stopped while writing frame at \(time)")
            }
            guard let buffer = copyPixel(dst, adaptor) else {
                throw ReplayError("cannot allocate output buffer")
            }
            guard adaptor.append(buffer, withPresentationTime: pts) else {
                throw ReplayError(writer.error?.localizedDescription ?? "append failed")
            }
            let found = reading.face != nil
            if found { faceFrames += 1 }
            events.append((time, reading.ev, found))
            csv += String(
                format: "%.6f,%.4f,%.4f,%.4f,%.4f,%d\n", locale: posix,
                arguments: [
                    time, reading.ev, reading.balance, reading.clipping, reading.luma, found ? 1 : 0,
                ])
        }
    }
} catch {
    writer.cancelWriting()
    fail("\(error)")
}
if reader.status == .failed {
    writer.cancelWriting()
    fail("reading failed: \(reader.error?.localizedDescription ?? "unknown error")")
}
guard !events.isEmpty, sessionStarted else {
    writer.cancelWriting()
    fail("no video frames decoded from \(input.path)")
}

writerInput.markAsFinished()
let finished = DispatchSemaphore(value: 0)
writer.finishWriting { finished.signal() }
finished.wait()
guard writer.status == .completed else {
    fail("writing failed: \(writer.error?.localizedDescription ?? "unknown error")")
}
do {
    try csv.write(to: csvURL, atomically: true, encoding: .utf8)
} catch {
    fail("cannot write \(csvURL.path): \(error.localizedDescription)")
}

let evs = events.map(\.ev)
let mean = evs.reduce(0, +) / Double(evs.count)
let variance = evs.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(evs.count)
var changes = [Double]()
var low = 0
for high in events.indices {
    while events[high].t - events[low].t > 0.5 { low += 1 }
    var minimum = events[high].ev
    var maximum = events[high].ev
    for j in low...high {
        minimum = min(minimum, events[j].ev)
        maximum = max(maximum, events[j].ev)
    }
    changes.append(maximum - minimum)
}
let largest = changes.max() ?? 0
let p95 = percentile(changes, 0.95)
let share = Double(faceFrames) / Double(events.count) * 100
print("wrote \(videoURL.path) and \(csvURL.path)")
print("frames: \(events.count)")
print(String(format: "exposure ev: min %.3f max %.3f std %.3f", evs.min() ?? 0, evs.max() ?? 0, variance.squareRoot()))
print(String(format: "ev change in 0.5 s: max %.3f p95 %.3f", largest, p95))
print(String(format: "face found: %.1f%% (%d/%d)", share, faceFrames, events.count))
