import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation

// Called only on the serial render queue.
final class Publisher {
    static let nativeUID = "6EAD27E7-91D3-4A10-8DB1-6B835214AB88"
    static let deviceUID: String = {
        let path =
            Bundle.main.bundlePath
            + "/Contents/Library/SystemExtensions/com.andresmarpz.Luma.Camera.systemextension"
        return FileManager.default.fileExists(atPath: path)
            ? nativeUID : "7626645E-4425-469E-9D8B-97E0FA59AC75"
    }()
    static let name = deviceUID == nativeUID ? "Luma Virtual Camera" : "OBS Virtual Camera"
    static var installed: Bool {
        let devices = readObjectIDs(
            CMIOObjectID(kCMIOObjectSystemObject),
            CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices)
        )
        return devices.contains { readString($0, CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID))?.uppercased() == deviceUID.uppercased() }
    }
    private static let width = 1920
    private static let height = 1080
    private static let timescale: CMTimeScale = 600_000_000
    private static let frameDuration = CMTime(value: 1, timescale: 30)
    private var deviceID: CMIOObjectID = 0
    private var streamID: CMIOObjectID = 0
    private var queue: CMSimpleQueue?
    private var nextCheck = 0.0
    private var lastStatus = ""
    private var lastSent = 0.0
    var onStatus: ((String) -> Void)?

    private func status(_ text: String) {
        if lastStatus != text {
            lastStatus = text
            onStatus?(text)
        }
    }

    func send(_ pixel: CVPixelBuffer, time: Double) {
        guard isValidFrame(pixel), time.isFinite, time >= 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextCheck {
            nextCheck = now + 2
            guard let match = findSinkStream() else {
                detach()
                status(Self.deviceUID == Self.nativeUID ? "Allow Luma Virtual Camera in Camera Extensions." : "Start OBS Virtual Camera. Retrying…")
                return
            }
            if deviceID != match.device || streamID != match.stream || queue == nil {
                detach()
                var q: Unmanaged<CMSimpleQueue>?
                guard CMIOStreamCopyBufferQueue(match.stream, { _, _, _ in }, nil, &q) == noErr,
                    let sink = q?.takeRetainedValue(),
                    CMIODeviceStartStream(match.device, match.stream) == noErr
                else {
                    status("Couldn’t start output. Stop other virtual camera senders.")
                    return
                }
                deviceID = match.device
                streamID = match.stream
                queue = sink
                lastSent = now
            }
        }
        guard queue != nil else { return }
        if enqueue(pixel, time: time) {
            lastSent = now
            status("Sending 1080p video")
        } else if now - lastSent > 1 {
            status("Output stalled. Reconnecting…")
            detach()
        }
    }

    func stop() {
        detach()
        nextCheck = 0
        lastStatus = ""
    }

    private func detach() {
        if streamID != 0 { CMIODeviceStopStream(deviceID, streamID) }
        queue = nil
        deviceID = 0
        streamID = 0
    }

    private func isValidFrame(_ pixel: CVPixelBuffer) -> Bool {
        CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA
            && CVPixelBufferGetWidth(pixel) == Self.width
            && CVPixelBufferGetHeight(pixel) == Self.height
            && CVPixelBufferGetIOSurface(pixel) != nil
    }

    private func enqueue(_ pixel: CVPixelBuffer, time: Double) -> Bool {
        guard let queue else { return false }
        let capacity = CMSimpleQueueGetCapacity(queue)
        let count = CMSimpleQueueGetCount(queue)
        guard capacity > 0, count >= 0, count < capacity else { return false }

        var format: CMVideoFormatDescription?
        guard
            CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixel,
                formatDescriptionOut: &format
            ) == noErr, let format
        else { return false }

        let pts = CMTime(
            value: CMTimeValue((time * Double(Self.timescale)).rounded()),
            timescale: Self.timescale
        )
        var timing = CMSampleTimingInfo(
            duration: Self.frameDuration,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard
            CMSampleBufferCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixel,
                dataReady: true,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: format,
                sampleTiming: &timing,
                sampleBufferOut: &sample
            ) == noErr, let sample
        else { return false }

        let raw = Unmanaged.passRetained(sample).toOpaque()
        guard CMSimpleQueueEnqueue(queue, element: raw) == noErr else {
            Unmanaged<CMSampleBuffer>.fromOpaque(raw).release()
            return false
        }
        return true
    }

    private func findSinkStream() -> (device: CMIOObjectID, stream: CMIOObjectID)? {
        let devices = Self.readObjectIDs(
            CMIOObjectID(kCMIOObjectSystemObject),
            CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices)
        )
        let uid = Self.deviceUID.uppercased()
        for device in devices {
            let deviceUID = Self.readString(device, CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID))
            guard deviceUID?.uppercased() == uid else { continue }
            let streams = Self.readObjectIDs(device, CMIOObjectPropertySelector(kCMIODevicePropertyStreams))
            guard streams.count > 1 else { continue }
            return (device, streams[1])
        }
        return nil
    }

    private static func readObjectIDs(_ object: CMIOObjectID, _ selector: CMIOObjectPropertySelector) -> [CMIOObjectID] {
        var address = CMIOObjectPropertyAddress(
            mSelector: selector,
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let stride = MemoryLayout<CMIOObjectID>.size
        guard size % UInt32(stride) == 0 else { return [] }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / stride)
        var used: UInt32 = 0
        let status = ids.withUnsafeMutableBytes { buffer -> OSStatus in
            CMIOObjectGetPropertyData(object, &address, 0, nil, size, &used, buffer.baseAddress)
        }
        guard status == noErr else { return [] }
        return Array(ids.prefix(min(ids.count, Int(used) / stride)))
    }

    private static func readString(_ object: CMIOObjectID, _ selector: CMIOObjectPropertySelector) -> String? {
        var address = CMIOObjectPropertyAddress(
            mSelector: selector,
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        let size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard CMIOObjectGetPropertyData(object, &address, 0, nil, size, &used, &value) == noErr,
            let value
        else { return nil }
        return value.takeRetainedValue() as String
    }

}
