#if DEBUG
import UIKit

/// In-memory `CloneService` for DEBUG builds and tests, against exactly the API of the backend.
/// A created or prepared clone moves `preparing(0.05)`, `preparing(…)`, `readyToInstall` over
/// `preparationDuration` (about 6 s) as the app asks again (`list`); its install link flips it to
/// `delivered`. Enabled for one demo app (`frame`, which is `delivered` in the mock catalog).
///
/// `-clonesMock` turns it on; `-clonesMockSeeded` starts with three clones of the demo app.
actor MockCloneService: CloneService {
    /// The scheme of the mock's install links; `CloneFeature.open` treats it as opened.
    static let linkScheme = "ruappstore-mock"
    /// The demo app: its slug, and the ID the catalog fixture gives it.
    static let demoAppIDs: Set<String> = ["frame", "01m3d8a1q4pka379a0fcr1j6vn"]
    private static let canonicalDemoID = "frame"

    private static let plain = MockCloneService()
    private static let seededShared = MockCloneService(seeded: true)

    static func shared(seeded: Bool) -> MockCloneService {
        seeded ? seededShared : plain
    }

    nonisolated static func isEnabled(appID: String) -> Bool {
        demoAppIDs.contains(appID)
    }

    private let latency: Duration
    private let preparationDuration: TimeInterval
    private let now: @Sendable () -> Date
    private var clones: [String: [AppClone]] = [:]
    private var preparingSince: [String: Date] = [:]
    private var nextNumber: [String: Int] = [:]
    private var queuedFailures: [APIError] = []
    /// Every Idempotency-Key received, in order (tests check each user action got its own).
    private(set) var receivedKeys: [String] = []
    /// The `display_name` of every create request (nil: none sent).
    private(set) var createdNames: [String?] = []

    init(
        seeded: Bool = false,
        latency: Duration = .milliseconds(300),
        preparationDuration: TimeInterval = 6,
        now: @escaping @Sendable () -> Date = { Date.now }
    ) {
        self.latency = latency
        self.preparationDuration = preparationDuration
        self.now = now
        if seeded {
            let id = Self.canonicalDemoID
            clones[id] = [
                AppClone(id: "mock-clone-2", appID: id, number: 2, name: "Frame 2", iconURL: nil, installState: .delivered, installationID: "mock-installation-2"),
                AppClone(id: "mock-clone-3", appID: id, number: 3, name: "Работа", iconURL: Self.writeIcon(Self.flatPNG(color: .systemOrange)), installState: .updateAvailable, installationID: nil),
                AppClone(id: "mock-clone-4", appID: id, number: 4, name: "Frame 4", iconURL: nil, installState: .readyToInstall, installationID: "mock-installation-4"),
            ]
            nextNumber[id] = 5
        }
    }

    /// The next mutating call fails with `error` (before it changes anything).
    func failNext(_ error: APIError) {
        queuedFailures.append(error)
    }

    // MARK: CloneService

    func list(appID: String) async throws -> [AppClone] {
        try await pause()
        try requireEnabled(appID)
        advance()
        return clones[Self.canonical(appID)] ?? []
    }

    func create(appID: String, name: String?, icon: Data?, idempotencyKey: String) async throws -> AppClone {
        try await pause()
        receivedKeys.append(idempotencyKey)
        createdNames.append(name)
        try requireEnabled(appID)
        try failIfQueued()
        let key = Self.canonical(appID)
        let number = nextNumber[key] ?? 2
        let given = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        try Self.validate(name: given, icon: icon)

        var clone = AppClone(
            id: "mock-clone-\(number)",
            appID: appID,
            number: number,
            name: given ?? "Frame \(number)",
            iconURL: icon.flatMap(Self.writeIcon),
            installState: .preparing(progress: 0.05),
            installationID: "mock-installation-\(number)"
        )
        clone.installState = .preparing(progress: 0.05)
        nextNumber[key] = number + 1
        clones[key, default: []].append(clone)
        preparingSince[clone.id] = now()
        return clone
    }

    func update(cloneID: String, name: String?, icon: CloneIconChange, idempotencyKey: String) async throws -> AppClone {
        try await pause()
        receivedKeys.append(idempotencyKey)
        try failIfQueued()
        guard name != nil || icon.isChange else {
            throw Self.invalid(["display_name": ["Укажите название или значок."]])
        }
        let given = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        var data: Data?
        if case .replace(let picture) = icon { data = picture }
        try Self.validate(name: given, icon: data)

        let (key, index) = try locate(cloneID)
        if let given { clones[key]![index].name = given }
        switch icon {
        case .keep: break
        case .reset: clones[key]![index].iconURL = nil
        case .replace(let picture): clones[key]![index].iconURL = Self.writeIcon(picture)
        }
        return clones[key]![index]
    }

    func delete(cloneID: String, idempotencyKey: String) async throws {
        try await pause()
        receivedKeys.append(idempotencyKey)
        try failIfQueued()
        let (key, index) = try locate(cloneID)
        clones[key]!.remove(at: index)
        preparingSince[cloneID] = nil
    }

    func prepare(cloneID: String, idempotencyKey: String) async throws -> AppClone {
        try await pause()
        receivedKeys.append(idempotencyKey)
        try failIfQueued()
        let (key, index) = try locate(cloneID)
        clones[key]![index].installState = .preparing(progress: 0.05)
        clones[key]![index].installationID = "mock-installation-\(clones[key]![index].number)"
        preparingSince[cloneID] = now()
        return clones[key]![index]
    }

    func installLink(installationID: String) async throws -> URL {
        try await pause()
        for key in clones.keys {
            if let index = clones[key]?.firstIndex(where: { $0.installationID == installationID }) {
                clones[key]![index].installState = .delivered
                return URL(string: "\(Self.linkScheme)://install/\(installationID)")!
            }
        }
        throw APIError(code: .notFound, status: 404)
    }

    // MARK: Simulation

    private func pause() async throws {
        if latency > .zero { try await Task.sleep(for: latency) }
    }

    private func requireEnabled(_ appID: String) throws {
        guard Self.isEnabled(appID: appID) else { throw APIError(code: .clonesDisabled, status: 404) }
    }

    private func failIfQueued() throws {
        if !queuedFailures.isEmpty { throw queuedFailures.removeFirst() }
    }

    private func locate(_ cloneID: String) throws -> (String, Int) {
        for (key, list) in clones {
            if let index = list.firstIndex(where: { $0.id == cloneID }) { return (key, index) }
        }
        throw APIError(code: .notFound, status: 404)
    }

    /// Preparing clones move on with the clock; one that has had its time is ready.
    private func advance() {
        for (key, list) in clones {
            for (index, clone) in list.enumerated() {
                guard case .preparing = clone.installState, let start = preparingSince[clone.id] else { continue }
                let elapsed = now().timeIntervalSince(start)
                if preparationDuration <= 0 || elapsed >= preparationDuration {
                    clones[key]![index].installState = .readyToInstall
                    preparingSince[clone.id] = nil
                } else {
                    clones[key]![index].installState = .preparing(progress: min(0.95, 0.05 + 0.9 * elapsed / preparationDuration))
                }
            }
        }
    }

    private static func canonical(_ appID: String) -> String {
        demoAppIDs.contains(appID) ? canonicalDemoID : appID
    }

    // MARK: Validation

    private static func invalid(_ fields: [String: [String]]) -> APIError {
        APIError(code: .validationFailed, message: "Данные не прошли проверку.", status: 422, fields: fields)
    }

    /// The server's rules: a name of 1 to 30 characters after trimming; a square PNG of 180 to 4096 px, at most 5 MB.
    private static func validate(name: String?, icon: Data?) throws {
        var fields: [String: [String]] = [:]
        if let name, name.isEmpty || name.count > 30 {
            fields["display_name"] = ["Название должно быть от 1 до 30 символов."]
        }
        if let icon {
            if icon.count > 5 * 1024 * 1024 {
                fields["icon"] = ["Значок не должен быть больше 5 МБ."]
            } else if let image = UIImage(data: icon)?.cgImage {
                if image.width != image.height {
                    fields["icon"] = ["Значок должен быть квадратным."]
                } else if image.width < 180 || image.width > 4096 {
                    fields["icon"] = ["Размер значка — от 180 до 4096 пикселей."]
                }
            } else {
                fields["icon"] = ["Значок должен быть изображением PNG."]
            }
        }
        if !fields.isEmpty { throw invalid(fields) }
    }

    // MARK: Pictures

    /// A flat square, so a custom icon is visibly not the original.
    static func flatPNG(color: UIColor, side: CGFloat = 256) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    /// The server would store the picture and send a URL; the mock keeps it in a temporary file.
    private static func writeIcon(_ data: Data) -> URL? {
        let folder = FileManager.default.temporaryDirectory.appending(path: "mock-clone-icons", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "\(UUID().uuidString).png")
        return (try? data.write(to: url)) == nil ? nil : url
    }
}
#endif
