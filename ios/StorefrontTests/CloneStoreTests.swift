import Foundation
import Testing
import UIKit
@testable import Storefront

/// `CloneStore` against `MockCloneService` with injected delays: a clone's life from creation to
/// delivery, edits, removal, and what a failed request leaves behind.
@MainActor
@Suite("Clone store")
struct CloneStoreTests {
    private final class Opened {
        var urls: [URL] = []
    }

    private let appID = "frame"

    private func make(
        seeded: Bool = false,
        opened: Opened = Opened(),
        service: MockCloneService? = nil
    ) -> (store: CloneStore, service: MockCloneService, opened: Opened) {
        let service = service ?? MockCloneService(seeded: seeded, latency: .zero, preparationDuration: 0.25)
        let store = CloneStore(
            appID: appID,
            appName: "Frame",
            service: service,
            openURL: { url in
                opened.urls.append(url)
                return true
            },
            pollInterval: .milliseconds(20)
        )
        return (store, service, opened)
    }

    /// Waits (at most 5 s) until `condition` holds.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<250 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    // MARK: Life of a clone

    @Test func createThenPreparingThenReadyThenDelivered() async throws {
        let (store, _, opened) = make(seeded: true)
        await store.load()
        #expect(store.clones.map(\.number) == [2, 3, 4])

        let clone = try await store.create(name: store.suggestedName, icon: nil)
        #expect(clone.number == 5)
        #expect(clone.name == "Frame 5")
        guard case .preparing = store.clones.last?.installState else {
            Issue.record("a new clone is preparing, got \(String(describing: store.clones.last?.installState))")
            return
        }

        // Ready: the install link opens by itself, because the customer started this clone.
        #expect(await eventually { !opened.urls.isEmpty })
        #expect(opened.urls.first?.scheme == MockCloneService.linkScheme)
        // The link flips the clone to delivered, and the poll that follows shows it.
        #expect(await eventually { store.clones.last?.installState == .delivered })
        #expect(opened.urls.count == 1)
        store.stop()
    }

    @Test func progressOfAClonePreparingIsItsOwn() async throws {
        // Slow enough that the clone is still preparing when the poll looks, whatever the machine's load.
        let (store, _, _) = make(service: MockCloneService(latency: .zero, preparationDuration: 30))
        await store.load()
        let clone = try await store.create(name: store.suggestedName, icon: nil)

        let moved = await eventually {
            if case .preparing(let progress?) = store.clones.first?.installState { progress > 0.05 } else { false }
        }
        #expect(moved, "state: \(String(describing: store.clones.first?.installState))")
        #expect(clone.installationID == "mock-installation-2")
        store.stop()
    }

    @Test func defaultNameUsesTheNextNumber() async {
        let (empty, _, _) = make()
        await empty.load()
        #expect(empty.suggestedName == "Frame 2")

        let (seeded, _, _) = make(seeded: true)
        await seeded.load()
        #expect(seeded.suggestedName == "Frame 5")
    }

    @Test func theNameTheSheetShowedIsAlwaysSentTrimmed() async throws {
        let (store, service, _) = make(seeded: true)
        await store.load()
        // The suggestion is only a guess at the server's next number; what was shown is what is sent.
        let clone = try await store.create(name: "  \(store.suggestedName) ", icon: nil)
        #expect(clone.name == "Frame 5")

        let custom = try await store.create(name: "Рабочий", icon: nil)
        #expect(custom.name == "Рабочий")
        #expect(await service.createdNames == ["Frame 5", "Рабочий"])
        store.stop()
    }

    // MARK: Edit and remove

    @Test func updatingAClone() async throws {
        let (store, _, _) = make(seeded: true)
        await store.load()
        let clone = try #require(store.clones.first)

        try await store.update(clone, name: "  Личный ", icon: .replace(MockCloneService.flatPNG(color: .systemTeal)))
        let renamed = try #require(store.clones.first)
        #expect(renamed.name == "Личный")
        #expect(renamed.iconURL != nil)
        // A rename does not touch the state.
        #expect(renamed.installState == .delivered)

        try await store.update(renamed, name: "Личный", icon: .reset)
        #expect(store.clones.first?.iconURL == nil)
    }

    @Test func updatingWithNothingChangedSendsNothing() async throws {
        let (store, service, _) = make(seeded: true)
        await store.load()
        let clone = try #require(store.clones.first)

        try await store.update(clone, name: " \(clone.name) ", icon: .keep)
        #expect(await service.receivedKeys.isEmpty)
    }

    @Test func deletingAClone() async throws {
        let (store, _, _) = make(seeded: true)
        await store.load()
        let clone = try #require(store.clones.first)

        try await store.delete(clone)
        #expect(store.clones.map(\.number) == [3, 4])
        // Numbers are never reused: the next clone is still 5.
        #expect(store.suggestedName == "Frame 5")
    }

    // MARK: Failures

    @Test func aFailedCreateLeavesTheListUnchangedAndSurfacesTheError() async throws {
        let (store, service, _) = make(seeded: true)
        await store.load()
        await service.failNext(APIError(code: .cloneUnsupported, status: 409))

        let error = await #expect(throws: APIError.self) {
            try await store.create(name: "Новый", icon: nil)
        }
        #expect(error?.code == .cloneUnsupported)
        #expect(CloneError.message(for: try #require(error)) == "Это приложение нельзя клонировать")
        #expect(store.clones.map(\.number) == [2, 3, 4])
    }

    @Test func validationMessagesFromTheServerAreShown() async throws {
        let (store, _, _) = make()
        await store.load()

        let error = await #expect(throws: APIError.self) {
            try await store.create(name: String(repeating: "я", count: 31), icon: nil)
        }
        #expect(error?.status == 422)
        #expect(CloneError.message(for: try #require(error)) == "Название должно быть от 1 до 30 символов.")
        #expect(store.clones.isEmpty)
    }

    @Test func everyUserActionGetsANewIdempotencyKey() async throws {
        let (store, service, _) = make()
        await store.load()
        await service.failNext(APIError(code: .validationFailed, status: 422))

        // The same sheet, tapped twice: the first answer was a 4xx, so the retry is a new action.
        _ = try? await store.create(name: "Раз", icon: nil)
        let clone = try await store.create(name: "Раз", icon: nil)
        try await store.update(clone, name: "Два", icon: .keep)
        try await store.delete(clone)

        let keys = await service.receivedKeys
        #expect(keys.count == 4)
        #expect(Set(keys).count == 4)
        store.stop()
    }

    @Test func clonesOfAnAppThatCannotBeClonedAreDisabled() async {
        let service = MockCloneService(latency: .zero)
        let store = CloneStore(appID: "tempo", appName: "Tempo", service: service)
        await store.load()

        guard case .failed(let error) = store.state else {
            Issue.record("expected a failed state")
            return
        }
        #expect(error.code == .clonesDisabled)
        #expect(CloneError.hidesSection(error))
    }

    // MARK: Row actions

    @Test func tappingADeliveredCloneStartsAFreshInstall() async throws {
        let (store, _, opened) = make(seeded: true)
        await store.load()
        let delivered = try #require(store.clones.first)
        #expect(delivered.installState == .delivered)

        await store.act(on: delivered)
        guard case .preparing = store.clones.first?.installState else {
            Issue.record("expected preparing")
            return
        }
        #expect(await eventually { !opened.urls.isEmpty })
        store.stop()
    }

    @Test func tappingAReadyCloneOpensItsInstallLink() async throws {
        let (store, _, opened) = make(seeded: true)
        await store.load()
        let ready = try #require(store.clones.last)
        #expect(ready.installState == .readyToInstall)

        await store.act(on: ready)
        #expect(opened.urls.map(\.absoluteString) == ["ruappstore-mock://install/mock-installation-4"])
        #expect(await eventually { store.clones.last?.installState == .delivered })
        store.stop()
    }

    @Test func theNameFieldCutsInputAtThirtyCharacters() {
        let long = String(repeating: "ы", count: 31)
        #expect(CloneStore.clamped(long).count == 30)
        #expect(CloneStore.clamped("Frame 2") == "Frame 2")
    }

    @Test func fallbackWordingNamesWhatFailed() {
        let unknown = APIError(code: .internal)
        #expect(CloneError.message(for: unknown, fallback: CloneError.saveFallback) == "Не получилось сохранить изменения. Попробуйте ещё раз.")
        #expect(CloneError.message(for: unknown, fallback: CloneError.removeFallback) == "Не получилось убрать клон. Попробуйте ещё раз.")
        // Wording the server gave wins over the fallback.
        #expect(CloneError.message(for: APIError(code: .cloneUnsupported), fallback: CloneError.removeFallback) == "Это приложение нельзя клонировать")
    }

    // MARK: Wire format

    @Test func decodesTheCloneList() throws {
        let json = """
        {"data":[
          {"id":"c1","number":2,"display_name":"Frame 2","icon_url":null,
           "install_state":{"status":"delivered","reason":null,"progress":null,"installation_id":"i1"}},
          {"id":"c2","number":3,"display_name":"Работа","icon_url":"https://cdn.example/c2.png",
           "install_state":{"status":"preparing","reason":null,"progress":0.4,"installation_id":"i2"}}
        ]}
        """
        let clones = try JSONDecoder.api.decode(CloneListEnvelope.self, from: Data(json.utf8)).data.map { AppClone($0, appID: "frame") }

        #expect(clones.map(\.number) == [2, 3])
        #expect(clones[0].iconURL == nil)
        #expect(clones[0].installState == .delivered)
        #expect(clones[0].installationID == "i1")
        #expect(clones[1].name == "Работа")
        #expect(clones[1].iconURL?.absoluteString == "https://cdn.example/c2.png")
        #expect(clones[1].installState == .preparing(progress: 0.4))
    }

    @Test func decodesThePrepareResponseThatIsTheInstallationOnly() throws {
        let json = """
        {"id":"i7","status":"READY_TO_INSTALL","status_reason":null,
         "app":{"id":"a1","name":"Frame","icon_url":null},"version":"4.1","build_number":"41",
         "preparation":{"stage":"DELIVERABLE","progress":1.0},"delivered_at":null,"updated_at":null,
         "clone":{"id":"c7","number":4,"display_name":"Работа","icon_url":"https://cdn.example/c7.png"}}
        """
        let clone = try #require(AppClone(try JSONDecoder.api.decode(InstallationDTO.self, from: Data(json.utf8))))
        #expect(clone.appID == "a1")

        #expect(clone.id == "c7")
        #expect(clone.number == 4)
        #expect(clone.name == "Работа")
        #expect(clone.iconURL?.absoluteString == "https://cdn.example/c7.png")
        #expect(clone.installState == .readyToInstall)
        #expect(clone.installationID == "i7")
    }

    @Test func decodesTheCreateResponseAndTheCloneOfAnInstallation() throws {
        let json = """
        {"clone":{"id":"c1","number":2,"display_name":"Frame 2","icon_url":null,
                  "install_state":{"status":"preparing","reason":null,"progress":0.05,"installation_id":"i1"}},
         "installation":{"id":"i1","status":"PREPARING","status_reason":null,
                         "app":{"id":"a1","name":"Frame","icon_url":null},"version":"4.1","build_number":"41",
                         "preparation":{"stage":"QUEUED","progress":0.1},"delivered_at":null,"updated_at":null,
                         "clone":{"id":"c1","number":2,"display_name":"Frame 2","icon_url":null}}}
        """
        let dto = try JSONDecoder.api.decode(CloneInstallationDTO.self, from: Data(json.utf8))
        let clone = AppClone(dto, appID: "a1")

        #expect(clone.id == "c1")
        #expect(clone.installationID == "i1")
        #expect(clone.installState == .preparing(progress: 0.1))
    }

    @Test(arguments: [
        (ErrorCode.appNotInstalled, "Сначала установите приложение на это устройство."),
        (ErrorCode.cloneUnsupported, "Это приложение нельзя клонировать"),
        (ErrorCode.clonesDisabled, "Клоны сейчас недоступны."),
        (ErrorCode.internal, CloneError.fallback),
        (ErrorCode.notFound, CloneError.fallback),
        (ErrorCode.offline, "Нет связи с сервером. Проверьте интернет."),
    ])
    func errorWording(code: ErrorCode, text: String) {
        #expect(CloneError.message(for: APIError(code: code)) == text)
    }
}

private nonisolated struct CloneListEnvelope: Decodable {
    let data: [CloneDTO]
}
