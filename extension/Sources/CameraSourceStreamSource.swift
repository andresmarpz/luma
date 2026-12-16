import Foundation
import CoreMedia
import CoreMediaIO

final class CameraSourceStreamSource: NSObject, CMIOExtensionStreamSource {
    weak var stream: CMIOExtensionStream?
    private let queue: DispatchQueue
    private var isStreaming = false

    private let propertyStates: [CMIOExtensionProperty: CMIOExtensionPropertyState<AnyObject>] = [
        .streamActiveFormatIndex: LumaVideoFormat.propertyState(NSNumber(value: 0)),
        .streamFrameDuration: LumaVideoFormat.propertyState(LumaVideoFormat.frameDurationDictionary),
        .streamMaxFrameDuration: LumaVideoFormat.propertyState(LumaVideoFormat.frameDurationDictionary)
    ]

    init(queue: DispatchQueue) {
        self.queue = queue
        super.init()
    }

    var formats: [CMIOExtensionStreamFormat] {
        [LumaVideoFormat.streamFormat]
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        Set(propertyStates.keys)
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        CMIOExtensionStreamProperties(dictionary: LumaVideoFormat.filteredProperties(propertyStates, for: properties))
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        for (key, state) in streamProperties.propertiesDictionary {
            switch key {
            case .streamActiveFormatIndex:
                guard let index = state.value as? NSNumber, index.intValue == 0 else {
                    throw LumaCamera.error("Only format index 0 is supported")
                }
            case .streamFrameDuration, .streamMaxFrameDuration:
                guard let dictionary = state.value as? NSDictionary else {
                    throw LumaCamera.error("Frame duration must be a CMTime dictionary")
                }
                let duration = LumaVideoFormat.frameDuration(from: dictionary)
                guard duration.isValid, CMTimeCompare(duration, LumaCamera.frameDuration) == 0 else {
                    throw LumaCamera.error("Only 30 fps is supported")
                }
            default:
                throw LumaCamera.error("Unsupported stream property")
            }
        }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        true
    }

    func startStream() throws {
        queue.sync {
            isStreaming = true
        }
    }

    func stopStream() throws {
        queue.sync {
            isStreaming = false
        }
    }

    // Must be called on queue by the sink stream. Frames are forwarded once and never cached.
    func deliver(_ sampleBuffer: CMSampleBuffer, discontinuity: CMIOExtensionStream.DiscontinuityFlags) {
        guard isStreaming, let stream else {
            return
        }
        stream.send(
            sampleBuffer,
            discontinuity: discontinuity,
            hostTimeInNanoseconds: LumaVideoFormat.hostTimeInNanoseconds()
        )
    }
}
