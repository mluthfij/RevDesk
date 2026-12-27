import CoreMediaIO
import Foundation

let providerSource = TabMonCameraProviderSource(clientQueue: nil)
CMIOExtensionProvider.startService(provider: providerSource.provider)
CFRunLoopRun()
