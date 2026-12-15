import Foundation
import CoreMediaIO

final class CameraProviderSource: NSObject, CMIOExtensionProviderSource {
    private let deviceSource = CameraDeviceSource()
    private var provider: CMIOExtensionProvider?

    private let propertyStates: [CMIOExtensionProperty: CMIOExtensionPropertyState<AnyObject>] = [
        .providerName: LumaVideoFormat.propertyState(LumaCamera.deviceName as NSString),
        .providerManufacturer: LumaVideoFormat.propertyState("Andres" as NSString)
    ]

    func install(provider: CMIOExtensionProvider) {
        self.provider = provider
        do {
            try provider.addDevice(deviceSource.device)
        } catch {
            preconditionFailure("Cannot add camera device: \(error)")
        }
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        Set(propertyStates.keys)
    }

    func connect(to client: CMIOExtensionClient) throws {
    }

    func disconnect(from client: CMIOExtensionClient) {
        deviceSource.clientDisconnected(client)
    }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        CMIOExtensionProviderProperties(dictionary: LumaVideoFormat.filteredProperties(propertyStates, for: properties))
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {
        throw LumaCamera.error("Provider properties are read-only")
    }
}
