import Testing
@testable import Storefront

/// The state table of redesign spec §3.1, row by row.
@Suite("Install button presentation")
struct InstallButtonTests {
    typealias Look = InstallButton.Presentation.Look
    typealias Foreground = InstallButton.Presentation.Foreground

    private func presentation(_ state: InstallState, _ size: InstallButton.Size, canOpen: Bool = false) -> InstallButton.Presentation {
        InstallButton.Presentation(state: state, size: size, canOpen: canOpen)
    }

    nonisolated struct Row: Sendable, CustomTestStringConvertible {
        var testDescription: String { name }
        let name: String
        let state: InstallState
        var canOpen = false
        let compact: (label: String, look: Look, foreground: Foreground)
        let large: (label: String, symbol: String?, look: Look, foreground: Foreground)
        var enabled = true
    }

    nonisolated static let rows: [Row] = [
        Row(name: "get", state: .get,
            compact: ("Получить", .tinted, .accent), large: ("Получить", "arrow.down", .filled, .onAccent)),
        Row(name: "update", state: .updateAvailable,
            compact: ("Обновить", .tinted, .accent), large: ("Обновить", "arrow.triangle.2.circlepath", .filled, .onAccent)),
        Row(name: "ready", state: .readyToInstall,
            compact: ("Установить", .filled, .onAccent), large: ("Установить", "arrow.down.circle.fill", .filled, .onAccent)),
        Row(name: "delivered", state: .delivered,
            compact: ("Заново", .tinted, .accent), large: ("Установить снова", "arrow.down", .tinted, .accent)),
        Row(name: "delivered, can open", state: .delivered, canOpen: true,
            compact: ("Открыть", .tinted, .accent), large: ("Открыть", nil, .filled, .onAccent)),
        Row(name: "failed", state: .failed(reason: nil),
            compact: ("Повторить", .tinted, .accent), large: ("Повторить", "arrow.clockwise", .tinted, .accent)),
        Row(name: "sign in", state: .notEligible(reason: .unauthenticated),
            compact: ("Войти", .tinted, .accent), large: ("Войти", nil, .filled, .onAccent)),
        Row(name: "session expired", state: .notEligible(reason: .sessionExpired),
            compact: ("Войти", .tinted, .accent), large: ("Войти", nil, .filled, .onAccent)),
        Row(name: "renew", state: .notEligible(reason: .subscriptionExpired),
            compact: ("Продлить", .tinted, .accent), large: ("Продлить", nil, .filled, .onAccent)),
        Row(name: "waiting", state: .notEligible(reason: .devicePendingApple),
            compact: ("Ожидание", .tinted, .secondary), large: ("Ожидание", "clock", .tinted, .secondary)),
        Row(name: "blocked", state: .notEligible(reason: .deviceNotEligible),
            compact: ("Недоступно", .tinted, .secondary), large: ("Недоступно", nil, .tinted, .secondary)),
        Row(name: "blocked, unknown reason", state: .notEligible(reason: nil),
            compact: ("Недоступно", .tinted, .secondary), large: ("Недоступно", nil, .tinted, .secondary)),
        Row(name: "unavailable", state: .unavailable,
            compact: ("Недоступно", .tinted, .tertiary), large: ("Недоступно", nil, .tinted, .tertiary), enabled: false),
    ]

    @Test(arguments: rows)
    func compactLabelLookAndEnabled(row: Row) {
        let result = presentation(row.state, .compact, canOpen: row.canOpen)
        #expect(result.label == row.compact.label)
        #expect(result.look == row.compact.look)
        #expect(result.foreground == row.compact.foreground)
        #expect(result.isEnabled == row.enabled)
        #expect(!result.showsProgress)
        // The symbol is the large button's.
        #expect(result.symbol == nil)
    }

    @Test(arguments: rows)
    func largeLabelSymbolLookAndEnabled(row: Row) {
        let result = presentation(row.state, .large, canOpen: row.canOpen)
        #expect(result.label == row.large.label)
        #expect(result.symbol == row.large.symbol)
        #expect(result.look == row.large.look)
        #expect(result.foreground == row.large.foreground)
        #expect(result.isEnabled == row.enabled)
        #expect(!result.showsProgress)
    }

    @Test(arguments: [InstallButton.Size.compact, .large])
    func preparingShowsProgressInPlaceOfAButton(size: InstallButton.Size) {
        let result = presentation(.preparing(progress: 0.4), size)
        #expect(result.showsProgress)
        #expect(result.look == .plain)
        #expect(!result.isEnabled)
    }

    @Test func onlyTheReadyStateIsFilledInLists() {
        let states: [InstallState] = [
            .get, .updateAvailable, .readyToInstall, .delivered, .failed(reason: nil),
            .notEligible(reason: .unauthenticated), .notEligible(reason: .subscriptionExpired),
            .notEligible(reason: .devicePendingApple), .notEligible(reason: nil), .unavailable,
        ]
        let filled = states.filter { presentation($0, .compact).look == .filled }
        #expect(filled == [.readyToInstall])
    }

    @Test func anExplicitPromptWinsOverTheReason() {
        let result = InstallButton.Presentation(state: .notEligible(reason: nil), size: .compact, prompt: .renew)
        #expect(result.label == "Продлить")
    }

    @Test func hintsExplainWhatTheLabelCannot() {
        #expect(InstallButton.hint(for: .get).isEmpty)
        #expect(InstallButton.hint(for: .unavailable) == "Приложение сейчас недоступно для установки.")
        #expect(!InstallButton.hint(for: .notEligible(reason: .unauthenticated)).isEmpty)
        #expect(!InstallButton.hint(for: .delivered).isEmpty)
    }

    @Test func liveRowStatusReplacesTheSubtitleWhileSomethingIsHappening() {
        #expect(RowStatus.live(for: .preparing(progress: 0.5)) == RowStatus(text: "Подписываем…", tone: .neutral))
        #expect(RowStatus.live(for: .preparing(progress: nil)) == RowStatus(text: "В очереди…", tone: .neutral))
        #expect(RowStatus.live(for: .readyToInstall) == RowStatus(text: "Готово к установке", tone: .positive))
        #expect(RowStatus.live(for: .failed(reason: nil)) == RowStatus(text: "Не удалось подготовить", tone: .negative))
        #expect(RowStatus.live(for: .get) == nil)
        #expect(RowStatus.live(for: .delivered) == nil)
        #expect(RowStatus.live(for: .updateAvailable) == nil)
    }
}
