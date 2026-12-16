import Foundation
import CoreMediaIO

final class CameraDeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    let sourceStream: CMIOExtensionStream
    let sinkStream: CMIOExtensionStream
    private let sourceStreamSource: CameraSourceStreamSource
    private let sinkStreamSource: CameraSinkStreamSource

    private let propertyStates: [CMIOExtensionProperty: CMIOExtensionPropertyState<AnyObject>] = [
        .deviceModel: LumaVideoFormat.propertyState(LumaCamera.deviceName as NSString),
        .deviceTransportType: LumaVideoFormat.propertyState(NSNumber(value: 0x76697274)),
        .deviceCanBeDefaultInputDevice: LumaVideoFormat.propertyState(NSNumber(value: true)),
        .deviceCanBeDefaultOutputDevice: LumaVideoFormat.propertyState(NSNumber(value: false))
    ]

    override init() {
        let queue = DispatchQueue(label: "com.andresmarpz.Luma.Camera.state")
        let sourceSource = CameraSourceStreamSource(queue: queue)
        let sinkSource = CameraSinkStreamSource(queue: queue)
        let source = CMIOExtensionStream(
            localizedName: "Luma Virtual Camera Video",
            streamID: LumaCamera.sourceStreamUUID,
            direction: .source,
            clockType: .hostTime,
            source: sourceSource
        )
        let sink = CMIOExtensionStream(
            localizedName: "Luma Virtual Camera Sink",
            streamID: LumaCamera.sinkStreamUUID,
            direction: .sink,
            clockType: .hostTime,
            source: sinkSource
        )

        sourceStreamSource = sourceSource
        sinkStreamSource = sinkSource
        sourceStream = source
        sinkStream = sink

        super.init()

        sourceSource.stream = source
        sinkSource.stream = sink
        sinkSource.sourceStreamSource = sourceSource

        device = CMIOExtensionDevice(
            localizedName: LumaCamera.deviceName,
            deviceID: LumaCamera.deviceUUID,
            legacyDeviceID: LumaCamera.deviceUUID.uuidString,
            source: self
        )
        do {
            try device.addStream(source)
            try device.addStream(sink)
        } catch {
            preconditionFailure("Cannot attach streams: \(error)")
        }
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        Set(propertyStates.keys)
    }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        CMIOExtensionDeviceProperties(dictionary: LumaVideoFormat.filteredProperties(propertyStates, for: properties))
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {
        throw LumaCamera.error("Device properties are read-only")
    }

    func clientDisconnected(_ client: CMIOExtensionClient) {
        sinkStreamSource.clientDisconnected(client)
    }
}
