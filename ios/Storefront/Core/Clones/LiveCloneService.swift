import Foundation

/// The backend's clones API (`CloneController`) on `APIClient`. Writes go as `multipart/form-data`
/// (the icon is a file part); an edit is a POST with `_method=PATCH`, since PHP parses multipart
/// bodies of POST requests only. Every write carries the `Idempotency-Key` the store made for
/// that one user action.
nonisolated struct LiveCloneService: CloneService {
    let api: APIClient

    func list(appID: String) async throws -> [AppClone] {
        try await api.get("/apps/\(appID)/clones", as: [CloneDTO].self).data.map { AppClone($0, appID: appID) }
    }

    func create(appID: String, name: String?, icon: Data?, idempotencyKey: String) async throws -> AppClone {
        let form = Self.form(name: name, icon: icon.map(CloneIconChange.replace) ?? .keep)
        let created = try await api.post("/apps/\(appID)/clones", form: form, idempotencyKey: idempotencyKey, as: CloneInstallationDTO.self).data
        return AppClone(created, appID: appID)
    }

    func update(cloneID: String, name: String?, icon: CloneIconChange, idempotencyKey: String) async throws -> AppClone {
        var form = Self.form(name: name, icon: icon)
        form.append("_method", "PATCH")
        let clone = try await api.post("/clones/\(cloneID)", form: form, idempotencyKey: idempotencyKey, as: CloneDTO.self).data
        // The response is the clone alone, without its app: `CloneStore` keeps its own app ID.
        return AppClone(clone, appID: "")
    }

    func delete(cloneID: String, idempotencyKey: String) async throws {
        _ = try await api.delete("/clones/\(cloneID)", idempotencyKey: idempotencyKey, as: NoContent.self)
    }

    func prepare(cloneID: String, idempotencyKey: String) async throws -> AppClone {
        let installation = try await api.post("/clones/\(cloneID)/prepare", idempotencyKey: idempotencyKey, as: InstallationDTO.self).data
        guard let clone = AppClone(installation) else { throw APIError(code: .invalidResponse) }
        return clone
    }

    func installLink(installationID: String) async throws -> URL {
        try await PreparationRepository(api: api).authorize(id: installationID).installUrl
    }

    /// `display_name` when given, then the icon: a PNG file part, or `reset_icon=1`.
    static func form(name: String?, icon: CloneIconChange) -> MultipartForm {
        var form = MultipartForm()
        if let name {
            form.append("display_name", name)
        }
        switch icon {
        case .keep:
            break
        case .reset:
            form.append("reset_icon", "1")
        case .replace(let png):
            form.append(file: png, name: "icon", filename: "icon.png", contentType: "image/png")
        }
        return form
    }
}
