import CoreMediaIO
import Foundation

let providerSource = RevDeskCameraProviderSource(clientQueue: nil)
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
