import Foundation
import Testing
@testable import Storefront

/// The DEBUG mock hooks the redesign's screenshots rely on: `-demoApp` and `-mockLibrary demo`.
@Suite("Mock demo hooks")
struct MockDemoHooksTests {
    private struct Envelope: Decodable {
        struct Detail: Decodable {
            let id: String
            let slug: String
            let name: String
            let subtitle: String
            let installState: InstallStateDTO
            let description: String
        }
        let data: Detail
    }

    private func detail(for requested: String) throws -> Envelope.Detail {
        let body = try MockTransport.matchingDetail(Fixtures.data("app-detail"), appsList: Fixtures.data("apps-list"), requested: requested)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Envelope.self, from: body).data
    }

    @Test(arguments: [
        ("tempo", "Tempo", "ready_to_install"),
        ("pixel-weather", "Pixel Weather", "preparing"),
        ("frame", "Frame", "delivered"),
        ("atlas", "Atlas", "not_eligible"),
        ("01m3d8a1q92df5bd93gb9b5q2p", "Orbit Mail", "failed"),
    ])
    func aKnownAppOpensInItsOwnState(requested: String, name: String, status: String) throws {
        let result = try detail(for: requested)
        #expect(result.name == name)
        #expect(result.installState.status == status)
        // Everything else is the fixture's.
        #expect(result.description.hasPrefix("Собирайте мысли"))
    }

    @Test func anUnknownAppKeepsTheFixture() throws {
        let result = try detail(for: "no-such-app")
        #expect(result.name == "Focus Notes")
        #expect(result.installState.status == "get")
    }

    @Test func demoLibraryUsesCatalogAppsAndTheDuplicateFrame() async throws {
        let library = try await APIClient.stubbed(StubTransport(body: Fixtures.data("library-demo"))).get("/library", as: [InstallationDTO].self).data
        let catalog = try await APIClient.stubbed(StubTransport(body: Fixtures.data("apps-list"))).get("/apps", as: [AppSummaryDTO].self).data
        let catalogIDs = Set(catalog.map(\.id))

        #expect(library.allSatisfy { catalogIDs.contains($0.app.id) })
        #expect(library.map(\.app.name) == ["Tempo", "Pixel Weather", "Orbit Mail", "Habit Garden", "Frame", "Frame"])
        #expect(library.map(\.installState) == [.readyToInstall, .preparing(progress: 0.4), .failed(reason: .incompatibleDevice), .delivered, .delivered, .delivered])
    }

    @Test func demoLibraryIsOnlyServedOnRequest() {
        #expect(MockTransport.usesDemoLibrary(["-mockLibrary", "demo"]))
        #expect(!MockTransport.usesDemoLibrary(["-mockLibrary"]))
        #expect(!MockTransport.usesDemoLibrary(["-mockLibrary", "other"]))
        #expect(!MockTransport.usesDemoLibrary([]))
    }
}
