import Foundation

/// The clones API of the backend, one method per endpoint: `LiveCloneService`, or in DEBUG builds
/// under `-clonesMock` the in-memory `MockCloneService`.
///
/// Every call that changes something takes the `Idempotency-Key` of that one user action. The
/// store makes a NEW key for every action and never reuses one after a failure (a 4xx answer to
/// a key is final: the server would replay it).
nonisolated protocol CloneService: Sendable {
    /// `GET /apps/{app}/clones` → `{data: [clone]}`.
    func list(appID: String) async throws -> [AppClone]

    /// `POST /apps/{app}/clones`, multipart `display_name` (optional: the server names the clone
    /// "<App> <number>") and `icon` (optional PNG, square, 180 to 4096 px, at most 5 MB) → 202 or 200
    /// `{clone, installation}`. The result is the clone with the installation's state and ID merged in.
    func create(appID: String, name: String?, icon: Data?, idempotencyKey: String) async throws -> AppClone

    /// `POST /clones/{clone}` with `_method=PATCH`, multipart `display_name?`, `icon?`, `reset_icon?`
    /// → `{data: clone}`. At least one field, else 422. The result's `appID` is not known to the server's
    /// answer: callers keep their own.
    func update(cloneID: String, name: String?, icon: CloneIconChange, idempotencyKey: String) async throws -> AppClone

    /// `DELETE /clones/{clone}` → 204.
    func delete(cloneID: String, idempotencyKey: String) async throws

    /// `POST /clones/{clone}/prepare` → the installation only (install, reinstall, update); its `clone` names the
    /// clone (`AppClone(_: InstallationDTO)`).
    func prepare(cloneID: String, idempotencyKey: String) async throws -> AppClone

    /// `POST /installations/{id}/authorize`: the `itms-services` link of a ready clone.
    func installLink(installationID: String) async throws -> URL
}
