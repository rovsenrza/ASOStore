import Foundation

/// What an installation installs: an app itself, or one of its clones. `InstallationCoordinator`
/// keys everything by it, so a clone's installation (it carries the same `app.id`) never replaces
/// the app's own, and both can be in flight at once.
nonisolated enum InstallTarget: Hashable, Sendable {
    case app(String)
    case clone(String)

    /// The target an installation is for: its `clone`, else its app.
    init(_ installation: InstallationDTO) {
        if let clone = installation.clone {
            self = .clone(clone.id)
        } else {
            self = .app(installation.app.id)
        }
    }

    /// Key in `ActiveInstallationStore`. An app's key is its bare ID, as stored before clones existed.
    var storageKey: String {
        switch self {
        case .app(let id): id
        case .clone(let id): Self.clonePrefix + id
        }
    }

    init(storageKey: String) {
        if storageKey.hasPrefix(Self.clonePrefix) {
            self = .clone(String(storageKey.dropFirst(Self.clonePrefix.count)))
        } else {
            self = .app(storageKey)
        }
    }

    private static let clonePrefix = "clone:"
}
