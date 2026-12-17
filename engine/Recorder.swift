import AVFoundation
import CoreVideo
import Foundation

// Copies frames into the writer's own pool so the capped render pool stays free.
// Called only on the render queue.
final class Recorder {
    private let folder = TuningFile.location.deletingLastPathComponent()
    private var request: URL { folder.appendingPathComponent("record") }
    private var file: URL { folder.appendingPathComponent("source.mov") }
    private let duration = 30.0
    private let bitRate = 40_000_000
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var startedAt: Double?
    private var lastCheck = 0.0

    func record(_ pixel: CVPixelBuffer, time: Double) {
        if writer == nil { checkRequest(pixel, time) }
        guard let writer, let input, let adaptor else { return }
        if let startedAt, time - startedAt >= duration {
            finish(writer)
            return
        }
        if writer.status == .failed {
            fail(writer.error?.localizedDescription ?? "write failed")
            return
        }
        // Drop a frame while the encoder is busy instead of blocking the render queue.
        guard writer.status == .writing, input.isReadyForMoreMediaData else { return }
        guard let copy = copy(pixel, adaptor) else { return }
        if startedAt == nil { startedAt = time }
        let stamp = CMTime(seconds: time - (startedAt ?? time), preferredTimescale: 600)
        guard adaptor.append(copy, withPresentationTime: stamp) else {
            fail(writer.error?.localizedDescription ?? "append failed")
            return
        }
    }

    private func checkRequest(_ pixel: CVPixelBuffer, _ time: Double) {
        guard time - lastCheck >= 1 else { return }
        lastCheck = time
        guard FileManager.default.fileExists(atPath: request.path) else { return }
        do {
            try FileManager.default.removeItem(at: request)
        } catch {
            fail("request: \(error.localizedDescription)")
            return
        }
        begin(pixel)
    }

    private func begin(_ pixel: CVPixelBuffer) {
        let width = CVPixelBufferGetWidth(pixel)
        let height = CVPixelBufferGetHeight(pixel)
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                fail("replace: \(error.localizedDescription)")
                return
            }
        }
        do {
            let writer = try AVAssetWriter(outputURL: file, fileType: .mov)
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitRate],
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height,
                ])
            guard writer.canAdd(input) else {
                fail("cannot add video input")
                return
            }
            writer.add(input)
            guard writer.startWriting() else {
                fail(writer.error?.localizedDescription ?? "start failed")
                return
            }
            writer.startSession(atSourceTime: .zero)
            self.writer = writer
            self.input = input
            self.adaptor = adaptor
            Diagnostics.write("record started \(width)x\(height) source.mov")
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func finish(_ writer: AVAssetWriter) {
        input?.markAsFinished()
        self.writer = nil
        input = nil
        adaptor = nil
        startedAt = nil
        writer.finishWriting {
            if writer.status == .completed {
                Diagnostics.write("record finished")
            } else {
                Diagnostics.write("record failed: \(writer.error?.localizedDescription ?? "finish failed")")
            }
        }
    }

    private func fail(_ reason: String) {
        Diagnostics.write("record failed: \(reason)")
        writer?.cancelWriting()
        writer = nil
        input = nil
        adaptor = nil
        startedAt = nil
    }

    private func copy(_ pixel: CVPixelBuffer, _ adaptor: AVAssetWriterInputPixelBufferAdaptor) -> CVPixelBuffer? {
        guard let pool = adaptor.pixelBufferPool else {
            fail("no pixel buffer pool")
            return nil
        }
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            fail("buffer pool \(status)")
            return nil
        }
        guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else {
            fail("lock source")
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            fail("lock copy")
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let source = CVPixelBufferGetBaseAddress(pixel),
            let destination = CVPixelBufferGetBaseAddress(buffer) else {
            fail("map buffer")
            return nil
        }
        let rows = min(CVPixelBufferGetHeight(pixel), CVPixelBufferGetHeight(buffer))
        let sourceRow = CVPixelBufferGetBytesPerRow(pixel)
        let destinationRow = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = min(sourceRow, destinationRow)
        for row in 0..<rows {
            memcpy(
                destination.advanced(by: row * destinationRow),
                source.advanced(by: row * sourceRow), bytes)
        }
        return buffer
    }
}
