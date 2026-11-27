import Foundation

// Wire types of the clones API. Keys are converted from snake_case by `APIClient`.

/// An item of `GET /apps/{app}/clones`, and the `clone` of the create response. Keys are
/// converted from snake_case by `APIClient`. `install_state` has the shape of an app card's.
nonisolated struct CloneDTO: Codable, Hashable, Sendable {
    let id: String
    let number: Int
    let displayName: String
    let iconUrl: URL?
    let installState: InstallStateDTO
}

/// The `clone` of an installation (`installation.clone`; null for an app's own installation).
nonisolated struct CloneRefDTO: Codable, Hashable, Sendable {
    let id: String
    let number: Int
    let displayName: String
    let iconUrl: URL?
}

/// `POST /apps/{app}/clones` (202 or 200): the new clone and its installation.
nonisolated struct CloneInstallationDTO: Codable, Hashable, Sendable {
    let clone: CloneDTO
    let installation: InstallationDTO
}

nonisolated extension AppClone {
    init(_ dto: CloneDTO, appID: String) {
        self.init(
            id: dto.id,
            appID: appID,
            number: dto.number,
            name: dto.displayName,
            iconURL: dto.iconUrl,
            installState: InstallState(dto.installState),
            installationID: dto.installState.installationId
        )
    }

    /// The clone as the create response describes it: the installation is the fresher word on the
    /// state and names the installation to follow.
    init(_ dto: CloneInstallationDTO, appID: String) {
        self.init(dto.clone, appID: appID)
        installState = dto.installation.installState
        installationID = dto.installation.id
    }
}

nonisolated extension AppClone {
    /// The clone an installation is for (`POST /clones/{clone}/prepare` answers with the installation
    /// only; its `clone` names the clone). nil for an app's own installation.
    init?(_ installation: InstallationDTO) {
        guard let ref = installation.clone else { return nil }
        self.init(
            id: ref.id,
            appID: installation.app.id,
            number: ref.number,
            name: ref.displayName,
            iconURL: ref.iconUrl,
            installState: installation.installState,
            installationID: installation.id
        )
    }
}
