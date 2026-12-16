import Foundation
import CoreMedia
import CoreMediaIO

final class CameraSinkStreamSource: NSObject, CMIOExtensionStreamSource {
    weak var stream: CMIOExtensionStream?
    weak var sourceStreamSource: CameraSourceStreamSource?
    private let queue: DispatchQueue
    private var activeClient: CMIOExtensionClient?
    private var isStreaming = false
    private var consumeGeneration: UInt64 = 0

    private let propertyStates: [CMIOExtensionProperty: CMIOExtensionPropertyState<AnyObject>] = [
        .streamSinkBufferQueueSize: LumaVideoFormat.propertyState(NSNumber(value: 1)),
        .streamSinkBuffersRequiredForStartup: LumaVideoFormat.propertyState(NSNumber(value: 1)),
        .streamSinkBufferUnderrunCount: LumaVideoFormat.propertyState(NSNumber(value: 0)),
        .streamSinkEndOfData: LumaVideoFormat.propertyState(NSNumber(value: 0))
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
            case .streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup:
                guard let number = state.value as? NSNumber, number.intValue > 0 else {
                    throw LumaCamera.error("Sink buffer count must be positive")
                }
            default:
                throw LumaCamera.error("Unsupported stream property")
            }
        }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        queue.sync {
            guard client.signingID == "com.andresmarpz.Luma" else { return false }
            if let activeClient, activeClient.clientID != client.clientID {
                return false
            }
            activeClient = client
            return true
        }
    }

    func startStream() throws {
        try queue.sync {
            guard let client = activeClient ?? stream?.streamingClients.first else {
                throw LumaCamera.error("No sink client is connected")
            }
            guard !isStreaming else {
                return
            }
            isStreaming = true
            consumeGeneration &+= 1
            consumeNext(from: client, generation: consumeGeneration)
        }
    }

    func stopStream() throws {
        queue.sync {
            isStreaming = false
            consumeGeneration &+= 1
            activeClient = nil
        }
    }

    func clientDisconnected(_ client: CMIOExtensionClient) {
        queue.sync {
            guard activeClient?.clientID == client.clientID else {
                return
            }
            isStreaming = false
            consumeGeneration &+= 1
            activeClient = nil
        }
    }

    // Called on queue while holding or synchronously entering it.
    private func consumeNext(from client: CMIOExtensionClient, generation: UInt64) {
        guard isStreaming,
              generation == consumeGeneration,
              activeClient?.clientID == client.clientID,
              let stream else {
            return
        }
        stream.consumeSampleBuffer(from: client) { [weak self] sampleBuffer, sequence, discontinuity, hasMoreSampleBuffers, error in
            guard let self else {
                return
            }
            self.queue.async {
                guard self.isStreaming, generation == self.consumeGeneration else {
                    return
                }
                if let sampleBuffer, LumaVideoFormat.isSupported(sampleBuffer) {
                    self.sourceStreamSource?.deliver(sampleBuffer, discontinuity: discontinuity)
                }
                if sampleBuffer != nil {
                    self.stream?.notifyScheduledOutputChanged(CMIOExtensionScheduledOutput(
                        sequenceNumber: sequence, hostTimeInNanoseconds: LumaVideoFormat.hostTimeInNanoseconds()))
                }
                if error != nil {
                    self.isStreaming = false
                    self.consumeGeneration &+= 1
                    return
                }
                if hasMoreSampleBuffers || sampleBuffer != nil {
                    self.consumeNext(from: client, generation: generation)
                } else {
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
                        self?.consumeNext(from: client, generation: generation)
                    }
                }
            }
        }
    }
}
