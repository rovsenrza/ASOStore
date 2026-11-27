import UIKit

/// Where the clones feature gets its service, and whether a page may show it.
enum CloneFeature {
    /// The service for this launch: the backend's (`LiveCloneService` on `api`), or in DEBUG with
    /// `-clonesMock` the in-memory mock (`-clonesMockSeeded`: with three clones of the demo app).
    static func service(api: APIClient) -> any CloneService {
        #if DEBUG
        if usesMock {
            return MockCloneService.shared(seeded: ProcessInfo.processInfo.arguments.contains("-clonesMockSeeded"))
        }
        #endif
        return LiveCloneService(api: api)
    }

    #if DEBUG
    /// `-clonesMock`: the mock service, which enables one demo app whatever its detail says.
    static var usesMock: Bool {
        ProcessInfo.processInfo.arguments.contains("-clonesMock")
    }
    #endif

    /// `clones_enabled` of the app detail response: false for the storefront app, apps that cannot be
    /// cloned, and while clones are off for this device. Under `-clonesMock` the mock's demo app too.
    static func clonesEnabled(for app: StoreApp) -> Bool {
        #if DEBUG
        if usesMock, MockCloneService.isEnabled(appID: app.id) { return true }
        #endif
        return app.clonesEnabled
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
