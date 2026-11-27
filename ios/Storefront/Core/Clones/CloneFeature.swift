import UIKit

/// Where the clones feature gets its service, and whether a page may show it.
enum CloneFeature {
    /// The service for this launch. nil (Release, or DEBUG without `-clonesMock`): the clones
    /// section does not exist. The live service is wired here when the backend ships.
    static func defaultService() -> (any CloneService)? {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-clonesMock") {
            return MockCloneService.shared(seeded: arguments.contains("-clonesMockSeeded"))
        }
        #endif
        return nil
    }

    /// `clones_enabled` of the app detail response: false for the storefront app and apps that
    /// cannot be cloned. `StoreApp` does not carry the flag yet (the detail DTO and mapping are
    /// outside package 5); until it does, the mock enables one demo app and nothing else is enabled.
    static func clonesEnabled(for app: StoreApp) -> Bool {
        #if DEBUG
        return MockCloneService.isEnabled(appID: app.id)
        #else
        return false
        #endif
    }

    /// The clones section needs the app on this device: delivered, or delivered with an update.
    static func isOnThisDevice(_ state: InstallState) -> Bool {
        switch state {
        case .delivered, .updateAvailable: true
        default: false
        }
    }

    /// Opens an install link. The mock's links use a scheme nothing handles, so DEBUG builds treat them as opened.
    static func open(_ url: URL) async -> Bool {
        #if DEBUG
        if url.scheme == MockCloneService.linkScheme { return true }
        #endif
        return await UIApplication.shared.open(url)
    }
}
