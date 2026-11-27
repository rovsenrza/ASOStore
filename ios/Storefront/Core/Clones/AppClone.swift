import Foundation

/// One clone of an app on this device (`GET /apps/{app}/clones`). Numbers start at 2 and are
/// never reused. A clone's install progress is its own: it is keyed by the clone's ID, never by
/// the app's (the app's `InstallationCoordinator` state is a different installation).
nonisolated struct AppClone: Identifiable, Hashable, Sendable {
    let id: String
    let appID: String
    let number: Int
    var name: String
    /// nil: the clone wears the original's icon.
    var iconURL: URL?
    var installState: InstallState
    /// The installation behind `installState`, when the server named one; needed to open the
    /// install link of a ready clone.
    var installationID: String?
}
