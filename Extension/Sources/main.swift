import Foundation
import CoreMediaIO

let providerSource = CameraProviderSource()
let provider = CMIOExtensionProvider(source: providerSource, clientQueue: nil)
providerSource.install(provider: provider)
CMIOExtensionProvider.startService(provider: provider)
RunLoop.main.run()
