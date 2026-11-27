import Foundation
import Testing
@testable import Storefront

/// The clones wire format (the backend's own examples in docs/api/examples) and the requests
/// `LiveCloneService` builds: multipart bodies, `_method=PATCH`, and an Idempotency-Key per action.
@MainActor
@Suite("Clones API")
struct CloneAPITests {
    // MARK: Decoding

    @Test func decodesTheCloneListExample() async throws {
        let api = APIClient.stubbed(StubTransport(body: try Fixtures.data("clones-list")))
        let clones = try await LiveCloneService(api: api).list(appID: "vk")

        #expect(clones.map(\.number) == [2, 3])
        #expect(clones[0].id == "01jk2b3c4d5e6f7g8h9j0k1m2n")
        #expect(clones[0].appID == "vk")
        #expect(clones[0].name == "VK Работа")
        #expect(clones[0].iconURL?.lastPathComponent.hasSuffix(".png") == true)
        #expect(clones[0].installState == .readyToInstall)
        #expect(clones[0].installationID == "01jk2c4d5e6f7g8h9j0k1m2n3p")
        #expect(clones[1].name == "VK 3")
        #expect(clones[1].iconURL == nil)
        #expect(clones[1].installState == .get)
        #expect(clones[1].installationID == nil)
    }

    @Test func decodesTheCloneCreatedExample() async throws {
        let response = try await APIClient.stubbed(StubTransport(status: 202, body: try Fixtures.data("clone-created")))
            .get("/apps/vk/clones", as: CloneInstallationDTO.self).data

        #expect(response.clone.displayName == "VK Работа")
        #expect(response.installation.status == .preparing)
        #expect(response.installation.clone?.id == response.clone.id)
        #expect(response.installation.clone?.number == 2)
        #expect(InstallTarget(response.installation) == .clone(response.clone.id))

        let clone = AppClone(response, appID: response.installation.app.id)
        #expect(clone.installationID == "01jk2c4d5e6f7g8h9j0k1m2n3p")
        #expect(clone.installState == .preparing(progress: 0))
    }

    @Test func anAppsOwnInstallationHasNoClone() async throws {
        let installation = try await APIClient.stubbed(StubTransport(body: try Fixtures.data("installation-ready")))
            .get("/installations/x", as: InstallationDTO.self).data

        #expect(installation.clone == nil)
        #expect(InstallTarget(installation) == .app(installation.app.id))
        #expect(AppClone(installation) == nil)
    }

    @Test func installTargetsRoundTripThroughTheStore() {
        let store = ActiveInstallationStore(url: FileManager.default.temporaryDirectory.appending(path: "active-\(UUID().uuidString).json"))
        store.save(.app("a1"), installationID: "i1")
        store.save(.clone("c1"), installationID: "i2")

        #expect(store.load() == [.app("a1"): "i1", .clone("c1"): "i2"])
        store.remove(.clone("c1"))
        #expect(store.load() == [.app("a1"): "i1"])
    }

    @Test func clonesEnabledDefaultsToFalse() throws {
        let fixture = try Fixtures.data("app-detail")
        let plain = try JSONDecoder.api.decode(Envelope<AppDetailDTO>.self, from: fixture).data
        #expect(plain.clonesEnabled == nil)
        #expect(StoreApp(plain).clonesEnabled == false)

        var object = try #require(JSONSerialization.jsonObject(with: fixture) as? [String: Any])
        var data = try #require(object["data"] as? [String: Any])
        data["clones_enabled"] = true
        object["data"] = data
        let enabled = try JSONDecoder.api.decode(Envelope<AppDetailDTO>.self, from: JSONSerialization.data(withJSONObject: object)).data
        #expect(StoreApp(enabled).clonesEnabled)
    }

    // MARK: Requests

    private func service() -> (LiveCloneService, ScriptedTransport) {
        let transport = ScriptedTransport { request in
            let path = request.url?.path() ?? ""
            switch request.httpMethod {
            case "DELETE":
                return (204, Data())
            case "POST" where path.hasSuffix("/prepare"):
                return (202, Self.preparedInstallation)
            case "POST" where path.hasSuffix("/clones"):
                return (202, try Fixtures.data("clone-created"))
            case "POST":
                return (200, Self.updatedClone)
            default:
                return (404, Data())
            }
        }
        return (LiveCloneService(api: .stubbed(transport)), transport)
    }

    @Test func createSendsAMultipartFormWithTheIconAndAKey() async throws {
        let (service, transport) = service()
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])

        let clone = try await service.create(appID: "vk", name: "VK Работа", icon: png, idempotencyKey: "key-create-1")

        #expect(clone.id == "01jk2b3c4d5e6f7g8h9j0k1m2n")
        #expect(clone.appID == "vk")
        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path() == "/api/v1/apps/vk/clones")
        #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == "key-create-1")
        let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        #expect(contentType.hasPrefix("multipart/form-data; boundary="))
        let boundary = String(contentType.dropFirst("multipart/form-data; boundary=".count))

        let body = try #require(request.httpBody)
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.hasPrefix("--\(boundary)\r\n"))
        #expect(text.contains("Content-Disposition: form-data; name=\"display_name\"\r\n\r\nVK Работа\r\n"))
        #expect(text.contains("Content-Disposition: form-data; name=\"icon\"; filename=\"icon.png\"\r\nContent-Type: image/png\r\n\r\n"))
        #expect(body.range(of: png) != nil)
        #expect(text.hasSuffix("--\(boundary)--\r\n"))
        #expect(!text.contains("_method"))
    }

    @Test func createWithoutAnIconSendsOnlyTheName() async throws {
        let (service, transport) = service()
        _ = try await service.create(appID: "vk", name: "VK 2", icon: nil, idempotencyKey: "key-create-2")

        let text = String(decoding: try #require(transport.requests.first?.httpBody), as: UTF8.self)
        #expect(text.contains("name=\"display_name\""))
        #expect(!text.contains("name=\"icon\""))
    }

    @Test func updateIsAPostWithMethodPatch() async throws {
        let (service, transport) = service()

        let clone = try await service.update(cloneID: "c1", name: "Работа", icon: .reset, idempotencyKey: "key-update-1")

        #expect(clone.name == "Работа")
        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path() == "/api/v1/clones/c1")
        #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == "key-update-1")
        #expect(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
        let text = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(text.contains("name=\"_method\"\r\n\r\nPATCH\r\n"))
        #expect(text.contains("name=\"display_name\"\r\n\r\nРабота\r\n"))
        #expect(text.contains("name=\"reset_icon\"\r\n\r\n1\r\n"))
        #expect(!text.contains("name=\"icon\""))
    }

    @Test func updateWithANewIconSendsTheFileAndNoName() async throws {
        let (service, transport) = service()
        _ = try await service.update(cloneID: "c1", name: nil, icon: .replace(Data([1, 2, 3])), idempotencyKey: "key-update-2")

        let text = String(decoding: try #require(transport.requests.first?.httpBody), as: UTF8.self)
        #expect(text.contains("filename=\"icon.png\""))
        #expect(!text.contains("display_name"))
        #expect(!text.contains("reset_icon"))
    }

    @Test func deleteAnswersNoContent() async throws {
        let (service, transport) = service()
        try await service.delete(cloneID: "c1", idempotencyKey: "key-delete-1")

        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "DELETE")
        #expect(request.url?.path() == "/api/v1/clones/c1")
        #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == "key-delete-1")
    }

    @Test func prepareReadsTheCloneOfTheInstallation() async throws {
        let (service, transport) = service()
        let clone = try await service.prepare(cloneID: "01jk2b3c4d5e6f7g8h9j0k1m2n", idempotencyKey: "key-prepare-1")

        #expect(clone.id == "01jk2b3c4d5e6f7g8h9j0k1m2n")
        #expect(clone.appID == "01m3by6km065c4v6e72eecghqw")
        #expect(clone.installState == .preparing(progress: 0))
        let request = try #require(transport.requests.first)
        #expect(request.url?.path() == "/api/v1/clones/01jk2b3c4d5e6f7g8h9j0k1m2n/prepare")
        #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == "key-prepare-1")
    }

    @Test func everyUserActionGetsItsOwnKey() async throws {
        let (service, transport) = service()
        let store = CloneStore(appID: "vk", appName: "VK", service: service, openURL: { _ in true }, pollInterval: .seconds(60))

        let first = try await store.create(name: "VK 2", icon: nil)
        _ = try? await store.create(name: "VK 2", icon: nil)
        try await store.update(first, name: "Работа", icon: .keep)
        try await store.delete(first)

        let keys = transport.requests.compactMap { $0.value(forHTTPHeaderField: "Idempotency-Key") }
        #expect(keys.count == 4)
        #expect(Set(keys).count == 4)
        #expect(keys.allSatisfy { !$0.isEmpty })
        store.stop()
    }

    @Test func readsAreSentWithoutAKey() async throws {
        let transport = StubTransport(body: try Fixtures.data("clones-list"))
        _ = try await LiveCloneService(api: .stubbed(transport)).list(appID: "vk")
        #expect(transport.lastRequest?.value(forHTTPHeaderField: "Idempotency-Key") == nil)
        #expect(transport.lastRequest?.httpMethod == "GET")
    }

    // MARK: Fixtures

    /// `POST /clones/{clone}/prepare`: the installation of `clone-created.json` alone.
    private nonisolated static var preparedInstallation: Data {
        let created = (try? Fixtures.data("clone-created")) ?? Data()
        guard var object = (try? JSONSerialization.jsonObject(with: created)) as? [String: Any],
              let data = object["data"] as? [String: Any] else { return Data() }
        object["data"] = data["installation"]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    /// `POST /clones/{clone}` (`_method=PATCH`): the clone alone.
    private nonisolated static var updatedClone: Data {
        Data("""
        {"data":{"id":"c1","number":2,"display_name":"Работа","icon_url":null,
          "install_state":{"status":"delivered","reason":null,"progress":null,"installation_id":"i1"}},
         "meta":{"request_id":"r1"},"error":null}
        """.utf8)
    }
}

private nonisolated struct Envelope<Payload: Decodable>: Decodable {
    let data: Payload
}
