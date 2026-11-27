import Foundation
import Testing
@testable import Storefront

@MainActor
@Suite("Catalog list refresh on return")
struct CatalogRefreshTests {
    private func catalog(_ transport: ScriptedTransport) -> CatalogRepository {
        CatalogRepository(api: .stubbed(transport), cache: ResponseCache(directory: FileManager.default.temporaryDirectory.appending(path: "refresh-tests-\(UUID().uuidString)")))
    }

    private func transport() -> ScriptedTransport {
        ScriptedTransport { _ in (200, try Fixtures.data("apps-list")) }
    }

    @Test func aFreshListIsLeftAlone() async throws {
        let transport = transport()
        let catalog = catalog(transport)
        let model = CatalogListModel()
        await model.reload(catalog)

        await model.refreshIfStale(catalog, now: .now.addingTimeInterval(30))

        #expect(transport.requests.count == 1)
    }

    @Test func aStaleListIsRefreshedWithoutTheSpinner() async throws {
        let transport = transport()
        let catalog = catalog(transport)
        let model = CatalogListModel()
        await model.reload(catalog)
        let before = model.apps

        await model.refreshIfStale(catalog, now: .now.addingTimeInterval(61))

        #expect(transport.requests.count == 2)
        #expect(model.apps == before)
        if case .loaded = model.state {} else { Issue.record("the list stayed on screen") }
    }

    @Test func aListThatNeverLoadedIsLoaded() async throws {
        let transport = transport()
        let model = CatalogListModel()

        await model.refreshIfStale(catalog(transport))

        #expect(transport.requests.count == 1)
        #expect(!model.apps.isEmpty)
    }

    @Test func aFailedListIsTriedAgainAtOnce() async throws {
        let failing = ScriptedTransport { _ in (500, Data(#"{"data":null,"meta":{"request_id":"x"},"error":{"code":"internal_error","message":"x","details":{}}}"#.utf8)) }
        let model = CatalogListModel()
        await model.reload(catalog(failing))
        #expect(model.state.value == nil)

        let working = transport()
        await model.refreshIfStale(catalog(working))

        #expect(working.requests.count == 1)
        #expect(!model.apps.isEmpty)
    }

    @Test func aFailedRefreshKeepsTheListOnScreen() async throws {
        let calls = Counter()
        let transport = ScriptedTransport { _ in
            if calls.next() == 1 { return (200, try Fixtures.data("apps-list")) }
            return (500, Data(#"{"data":null,"meta":{"request_id":"x"},"error":{"code":"internal_error","message":"x","details":{}}}"#.utf8))
        }
        let catalog = catalog(transport)
        let model = CatalogListModel()
        await model.reload(catalog)

        await model.refreshIfStale(catalog, now: .now.addingTimeInterval(120))

        #expect(!model.apps.isEmpty)
    }
}

private nonisolated final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}
