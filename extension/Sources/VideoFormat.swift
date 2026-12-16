import Foundation
import CoreMedia
import CoreMediaIO

enum LumaCamera {
    static let deviceName = "Luma Virtual Camera"
    static let deviceUUID = UUID(uuidString: "6EAD27E7-91D3-4A10-8DB1-6B835214AB88")!
    static let sourceStreamUUID = UUID(uuidString: "6EAD27E8-91D3-4A10-8DB1-6B835214AB88")!
    static let sinkStreamUUID = UUID(uuidString: "6EAD27E9-91D3-4A10-8DB1-6B835214AB88")!
    static let width = 1920
    static let height = 1080
    static let pixelFormat = kCVPixelFormatType_32BGRA
    static let frameDuration = CMTime(value: 1, timescale: 30)
    static let errorDomain = "com.andresmarpz.Luma.Camera"

    static func error(_ description: String, code: Int = 1) -> NSError {
        NSError(domain: errorDomain, code: code, userInfo: [NSLocalizedDescriptionKey: description])
    }
}

enum LumaVideoFormat {
    static let formatDescription: CMFormatDescription = {
        var description: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: LumaCamera.pixelFormat,
            width: Int32(LumaCamera.width),
            height: Int32(LumaCamera.height),
            extensions: nil,
            formatDescriptionOut: &description
        )
        precondition(status == noErr && description != nil, "Cannot create BGRA format description")
        return description!
    }()

    static let streamFormat = CMIOExtensionStreamFormat(
        formatDescription: formatDescription,
        maxFrameDuration: LumaCamera.frameDuration,
        minFrameDuration: LumaCamera.frameDuration,
        validFrameDurations: [LumaCamera.frameDuration]
    )

    static let frameDurationDictionary: NSDictionary = {
        guard let dictionary = CMTimeCopyAsDictionary(LumaCamera.frameDuration, allocator: kCFAllocatorDefault) else {
            preconditionFailure("Cannot encode frame duration")
        }
        return dictionary
    }()

    static func propertyState(_ value: AnyObject?) -> CMIOExtensionPropertyState<AnyObject> {
        CMIOExtensionPropertyState<AnyObject>(value: value, attributes: nil)
    }

    static func filteredProperties(
        _ states: [CMIOExtensionProperty: CMIOExtensionPropertyState<AnyObject>],
        for requested: Set<CMIOExtensionProperty>
    ) -> [CMIOExtensionProperty: CMIOExtensionPropertyState<AnyObject>] {
        states.filter { requested.contains($0.key) }
    }

    static func frameDuration(from dictionary: NSDictionary) -> CMTime {
        CMTimeMakeFromDictionary(dictionary as CFDictionary)
    }

    static func isSupported(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              CMSampleBufferGetNumSamples(sampleBuffer) == 1,
              let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return false
        }
        guard CVPixelBufferGetPixelFormatType(imageBuffer) == LumaCamera.pixelFormat,
              CVPixelBufferGetWidth(imageBuffer) == LumaCamera.width,
              CVPixelBufferGetHeight(imageBuffer) == LumaCamera.height else {
            return false
        }
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        return timestamp.isValid
            && duration.isValid
            && CMTimeCompare(duration, .zero) > 0
    }

    static func hostTimeInNanoseconds() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }
}
