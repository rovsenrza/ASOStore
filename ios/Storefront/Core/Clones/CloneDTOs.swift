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

extension AppClone {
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

/// `POST /clones/{clone}/prepare` answers with the installation only; its `clone` says which clone.
/// (`InstallationDTO` does not decode `clone` yet, so the same payload is read twice.)
nonisolated struct PreparedCloneDTO: Decodable, Hashable, Sendable {
    let installation: InstallationDTO
    let clone: CloneRefDTO

    private enum CodingKeys: String, CodingKey {
        case clone
    }

    init(from decoder: any Decoder) throws {
        installation = try InstallationDTO(from: decoder)
        clone = try decoder.container(keyedBy: CodingKeys.self).decode(CloneRefDTO.self, forKey: .clone)
    }
}

extension AppClone {
    init(_ dto: PreparedCloneDTO, appID: String) {
        self.init(
            id: dto.clone.id,
            appID: appID,
            number: dto.clone.number,
            name: dto.clone.displayName,
            iconURL: dto.clone.iconUrl,
            installState: dto.installation.installState,
            installationID: dto.installation.id
        )
    }
}

