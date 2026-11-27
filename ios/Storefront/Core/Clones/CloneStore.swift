import Foundation
import Combine

/// The clones of one app, for one app page: the list, what is in flight, and the actions on it.
///
/// Clone installs are followed here, keyed by clone ID: the list answers with every clone's state at
/// once, so one poll of it covers them all. (`InstallationCoordinator` keys by install target, so a
/// clone's installation that reaches it does not replace the app's own either.) While a clone is
/// `preparing`, or after its install link was opened, the store asks the list again every
/// `pollInterval`.
@MainActor
final class CloneStore: ObservableObject {
    nonisolated static let maxNameLength = 30

    @Published private(set) var state: LoadState<[AppClone]> = .loading
    /// Clones with a request in flight: their button is busy and ignores taps.
    @Published private(set) var busy: Set<String> = []
    /// What went wrong with the last row action (install, open the link), for the section.
    @Published private(set) var actionError: APIError?

    let appID: String
    let appName: String
    private let service: any CloneService
    private let openURL: @MainActor (URL) async -> Bool
    private let pollInterval: Duration
    private let maxWatchedPolls: Int
    private let makeKey: @Sendable () -> String
    private var pollTask: Task<Void, Never>?
    /// Clones the customer just started: open the install link as soon as one is ready.
    private var autoInstall: Set<String> = []
    /// Clones whose link was opened: polls left while waiting for the server to see the download.
    private var watching: [String: Int] = [:]
    private var restarted: Set<String> = []
    private var isActive = true

    init(
        appID: String,
        appName: String,
        service: any CloneService,
        openURL: @escaping @MainActor (URL) async -> Bool = { await CloneFeature.open($0) },
        pollInterval: Duration = .seconds(2),
        maxWatchedPolls: Int = 60,
        makeKey: @escaping @Sendable () -> String = { UUID().uuidString }
    ) {
        self.appID = appID
        self.appName = appName
        self.service = service
        self.openURL = openURL
        self.pollInterval = pollInterval
        self.maxWatchedPolls = maxWatchedPolls
        self.makeKey = makeKey
    }

    var clones: [AppClone] { state.value ?? [] }

    /// The name field's input, cut to the limit: the 31st character is not accepted.
    nonisolated static func clamped(_ name: String) -> String {
        String(name.prefix(maxNameLength))
    }

    /// The name the sheet offers: «<App> <number>» with the next number as far as this device knows. The
    /// server owns the numbers (they are never reused), so it can be off by a few; what the sheet showed is
    /// what is sent.
    var suggestedName: String {
        "\(appName) \(max(clones.map(\.number).max() ?? 1, 1) + 1)"
    }

    // MARK: Loading

    /// The list. The first request shows the skeleton; later ones keep what is shown on failure.
    func load() async {
        do {
            let list = try await service.list(appID: appID)
            state = .loaded(list)
            ensurePolling()
        } catch is CancellationError {
            return
        } catch {
            if state.value == nil { state = LoadState(error: error) }
        }
    }

    /// The page went away: stop asking.
    func stop() {
        isActive = false
        pollTask?.cancel()
        pollTask = nil
    }

    /// The page is back, or the app became active: look again, and open what became ready meanwhile.
    func resume() async {
        isActive = true
        await load()
        await openReadyClones()
    }

    // MARK: Actions

    /// «Установить» in the sheet: creates the clone and starts preparing it. Every call is a new user
    /// action and carries a new Idempotency-Key, including a retry after a failure.
    @discardableResult
    func create(name: String, icon: Data?) async throws -> AppClone {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Always the name the sheet showed: numbers are never reused, so the server's own default can differ
        // from the suggestion.
        let clone = try await perform { try await self.service.create(appID: self.appID, name: trimmed, icon: icon, idempotencyKey: self.makeKey()) }
        upsert(clone)
        autoInstall.insert(clone.id)
        actionError = nil
        ensurePolling()
        return clone
    }

    /// «Сохранить» in the sheet. Only what changed is sent; nothing changed, nothing is sent.
    func update(_ clone: AppClone, name: String, icon: CloneIconChange) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let newName = trimmed == clone.name ? nil : trimmed
        guard newName != nil || icon.isChange else { return }
        let updated = try await perform { try await self.service.update(cloneID: clone.id, name: newName, icon: icon, idempotencyKey: self.makeKey()) }
        // The server's word on the state is the list's; a rename does not change it. The response is
        // the clone alone, so the app ID stays the store's.
        let current = clones.first { $0.id == clone.id }
        upsert(AppClone(
            id: updated.id,
            appID: appID,
            number: updated.number,
            name: updated.name,
            iconURL: updated.iconURL,
            installState: current?.installState ?? updated.installState,
            installationID: current?.installationID ?? updated.installationID
        ))
    }

    /// «Убрать из списка».
    func delete(_ clone: AppClone) async throws {
        try await perform { try await self.service.delete(cloneID: clone.id, idempotencyKey: self.makeKey()) }
        autoInstall.remove(clone.id)
        watching[clone.id] = nil
        if case .loaded(let list) = state {
            state = .loaded(list.filter { $0.id != clone.id })
        }
    }

    /// The button of a clone row was tapped: the same state-to-action mapping as
    /// `InstallationCoordinator.act(on:)`. A second tap while a request is in flight does nothing.
    func act(on clone: AppClone) async {
        guard !busy.contains(clone.id) else { return }
        actionError = nil
        switch clone.installState {
        case .get, .delivered, .updateAvailable, .failed:
            autoInstall.insert(clone.id)
            await prepare(clone)
        case .readyToInstall:
            await install(clone)
        case .preparing:
            // Polling may have given up: look again.
            ensurePolling()
        case .unavailable, .notEligible:
            break
        }
    }

    func dismissActionError() {
        actionError = nil
    }

    // MARK: Requests

    private func prepare(_ clone: AppClone) async {
        guard busy.insert(clone.id).inserted else { return }
        defer { busy.remove(clone.id) }
        do {
            let prepared = try await service.prepare(cloneID: clone.id, idempotencyKey: makeKey())
            upsert(prepared)
            ensurePolling()
        } catch let error as APIError {
            actionError = error
            autoInstall.remove(clone.id)
        } catch {
            actionError = APIError(code: .internal)
            autoInstall.remove(clone.id)
        }
    }

    private func install(_ clone: AppClone) async {
        guard busy.insert(clone.id).inserted else { return }
        defer { busy.remove(clone.id) }
        autoInstall.remove(clone.id)
        do {
            // A list that did not name the installation: prepare answers with the existing one.
            var target = clone
            if target.installationID == nil {
                target = try await service.prepare(cloneID: clone.id, idempotencyKey: makeKey())
                upsert(target)
            }
            guard let installationID = target.installationID else {
                actionError = APIError(code: .artifactNotInstallable)
                return
            }
            let link = try await service.installLink(installationID: installationID)
            restarted.remove(clone.id)
            if await openURL(link) == false {
                actionError = APIError(code: .artifactNotInstallable)
            }
            watching[clone.id] = maxWatchedPolls
            ensurePolling()
        } catch let error as APIError where Self.isStale(error) && !restarted.contains(clone.id) {
            // The build behind this installation is gone: start a fresh one, once.
            restarted.insert(clone.id)
            autoInstall.insert(clone.id)
            busy.remove(clone.id)
            await prepare(clone)
        } catch let error as APIError {
            actionError = error
        } catch {
            actionError = APIError(code: .internal)
        }
    }

    private static func isStale(_ error: APIError) -> Bool {
        [.artifactNotInstallable, .notFound, .installTokenExpired].contains(error.code)
    }

    /// Runs a request on behalf of the sheet: every failure surfaces as an `APIError`.
    private func perform<Result>(_ request: () async throws -> Result) async throws -> Result {
        do {
            return try await request()
        } catch let error as APIError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw APIError(code: .internal)
        }
    }

    private func upsert(_ clone: AppClone) {
        var list = clones
        if let index = list.firstIndex(where: { $0.id == clone.id }) {
            list[index] = clone
        } else {
            list.append(clone)
        }
        state = .loaded(list)
    }

    // MARK: Polling

    private var needsPolling: Bool {
        isActive && (clones.contains { if case .preparing = $0.installState { true } else { false } } || !watching.isEmpty)
    }

    private func ensurePolling() {
        guard pollTask == nil, needsPolling else { return }
        pollTask = Task { [weak self] in
            var failures = 0
            while let self, !Task.isCancelled, self.needsPolling {
                try? await Task.sleep(for: self.pollInterval)
                guard !Task.isCancelled else { break }
                do {
                    let list = try await self.service.list(appID: self.appID)
                    failures = 0
                    self.merge(list)
                    await self.openReadyClones()
                } catch is CancellationError {
                    break
                } catch {
                    failures += 1
                    if failures >= 5 { break }
                }
            }
            self?.pollTask = nil
        }
    }

    /// The server's list is the truth; clones whose install link was opened also use up one of the
    /// polls they are watched for.
    private func merge(_ list: [AppClone]) {
        state = .loaded(list)
        for id in Array(watching.keys) {
            guard let clone = list.first(where: { $0.id == id }) else {
                watching[id] = nil
                continue
            }
            switch clone.installState {
            case .readyToInstall:
                // Opened but not downloaded yet: keep looking, a bounded number of times.
                watching[id, default: 0] -= 1
                if watching[id, default: 0] <= 0 { watching[id] = nil }
            default:
                watching[id] = nil
            }
        }
    }

    /// Clones the customer started that are now ready: open their install links, one at a time.
    private func openReadyClones() async {
        guard isActive else { return }
        for clone in clones where autoInstall.contains(clone.id) && clone.installState == .readyToInstall {
            await install(clone)
        }
    }
}
