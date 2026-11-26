import XCTest

/// Catalog screens against the bundled API examples (IMPLEMENTATION_PLAN
/// Phase 4 gate): content, navigation, search, and the empty, offline and
/// authentication, expiry, and server-error states.
final class CatalogUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(_ scenario: String? = nil, tab: String? = nil, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-apiMode", "mock", "-resetCache"] + extra
        if let scenario {
            app.launchArguments += ["-mockScenario", scenario]
        }
        if let tab {
            app.launchArguments += ["-demoTab", tab]
        }
        app.launch()
        return app
    }

    @MainActor
    func testTodayShowsTheFeedAndOpensAnApp() {
        let app = launch()

        XCTAssertTrue(app.staticTexts["Focus Notes"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Недавно обновлённые"].exists)

        app.staticTexts["Focus Notes"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Об этом приложении"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Установить Focus Notes"].exists)
    }

    @MainActor
    func testSearchFindsAppsByTitle() {
        let app = launch(tab: "search")

        let field = app.textFields["search-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        // Before typing, the «Обновлено» list is shown with its total.
        XCTAssertTrue(app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Обновлено")).firstMatch.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("почта")

        XCTAssertTrue(app.staticTexts["Orbit Mail"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Tempo"].exists)
    }

    @MainActor
    func testBrowseOpensACategory() {
        let app = launch()

        let productivity = app.buttons["category-productivity"]
        for _ in 0..<6 where !productivity.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(productivity.waitForExistence(timeout: 10))
        productivity.tap()

        XCTAssertTrue(app.navigationBars["Продуктивность"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Focus Notes"].exists)
        XCTAssertFalse(app.staticTexts["Orbit Mail"].exists)
    }

    @MainActor
    func testOfflineShowsRetry() {
        let app = launch("offline")

        XCTAssertTrue(app.staticTexts["Нет подключения"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Повторить"].exists)
    }

    @MainActor
    func testEmptyCatalog() {
        let app = launch("empty")

        XCTAssertTrue(app.staticTexts["Здесь пока пусто"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testServerErrorShowsRequestId() {
        let app = launch("error")

        XCTAssertTrue(app.staticTexts["Что-то пошло не так"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "mock-error")).firstMatch.exists)
    }

    @MainActor
    func testUnauthorizedCatalogRequestsShowSignInState() {
        let app = launch("unauthorized", tab: "catalog")

        XCTAssertTrue(app.staticTexts["Нужен вход"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Войдите в аккаунт, чтобы продолжить."].exists)
        // Signing in is the way forward; retrying stays possible.
        XCTAssertTrue(app.buttons["state-sign-in"].exists)
        XCTAssertTrue(app.buttons["Повторить"].exists)
    }

    @MainActor
    func testSignedOutStateOpensTheAccountSheet() {
        let app = launch("unauthorized", tab: "catalog")

        let signIn = app.buttons["state-sign-in"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        XCTAssertEqual(signIn.label, "Войти")
        signIn.tap()

        XCTAssertTrue(app.navigationBars["Аккаунт"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.textFields["Эл. почта"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testSignedOutManagerOffersSignIn() {
        let app = launch("unauthorized", tab: "manager")

        // The library sits below the import cards: scroll until the state is on screen.
        let signIn = app.buttons["state-sign-in"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 10))
        for _ in 0..<6 where !signIn.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(app.staticTexts["Нужен вход"].exists)
        signIn.tap()
        XCTAssertTrue(app.navigationBars["Аккаунт"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testSigningOutAsksFirst() {
        let app = launch(extra: ["-mockSignedIn"])

        let account = app.buttons["account-button"]
        XCTAssertTrue(account.waitForExistence(timeout: 10))
        account.tap()
        let details = app.buttons["account-details"]
        XCTAssertTrue(details.waitForExistence(timeout: 10))
        details.tap()

        let signOut = app.buttons["sign-out"]
        XCTAssertTrue(signOut.waitForExistence(timeout: 10))
        for _ in 0..<4 where !signOut.isHittable {
            app.swipeUp()
        }
        signOut.tap()

        // Nothing happens until the customer confirms.
        XCTAssertTrue(app.staticTexts["Выйти из аккаунта?"].waitForExistence(timeout: 10))
        // Still signed in: the account page is still there behind the dialog.
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "anna@example.com")).firstMatch.exists)
    }

    @MainActor
    func testSubscriptionAboutToEndShowsTheRenewBanner() {
        let app = launch(extra: ["-mockSignedIn", "-mockSubscriptionDaysLeft", "3", "-subscriptionNoticeDismissedAt", "0"])

        // Title and detail are read as one element.
        let banner = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Подписка заканчивается через 3 дня")).firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["subscription-renew"].exists)
    }

    @MainActor
    func testExpiredCatalogRequestsShowRenewalState() {
        let app = launch("expired", tab: "catalog")

        XCTAssertTrue(app.staticTexts["Сеанс истёк"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Войдите снова, чтобы продолжить."].exists)
        XCTAssertTrue(app.buttons["state-sign-in"].exists)
        XCTAssertTrue(app.buttons["Повторить"].exists)
    }

    @MainActor
    func testManagerShowsServerInstallations() {
        let app = launch(tab: "manager", extra: ["-mockSignedIn", "-mockLibrary", "demo"])

        XCTAssertTrue(app.staticTexts["Мои приложения"].waitForExistence(timeout: 10))
        // Rows are combined for VoiceOver, so match inside any element's label.
        let tempo = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Tempo")).firstMatch
        XCTAssertTrue(tempo.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["На этом iPhone"].exists || app.staticTexts["Обновления"].exists)

        // The import entries sit below the library and the list is lazy: scroll until they exist.
        let file = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Файл с iPhone")).firstMatch
        for _ in 0..<6 where !file.exists {
            app.swipeUp()
        }
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "По ссылке")).firstMatch.exists)
    }

    @MainActor
    func testCatalogListsEveryAppAndFiltersByKindAndCategory() {
        let app = launch(tab: "catalog")

        // One list with every app: games and apps alike, without opening a shelf.
        XCTAssertTrue(app.staticTexts["Orbit Mail"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Каталог"].exists)

        app.buttons["kind-games"].tap()
        XCTAssertTrue(app.staticTexts["Neon Drift"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Orbit Mail"].exists)

        app.buttons["kind-all"].tap()
        let productivity = app.buttons["category-productivity"]
        XCTAssertTrue(productivity.waitForExistence(timeout: 10))
        productivity.tap()
        XCTAssertTrue(app.staticTexts["Focus Notes"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Orbit Mail"].exists)
    }

    @MainActor
    func testHeaderOpensTheAccountSheet() {
        let app = launch()

        let account = app.buttons["account-button"]
        XCTAssertTrue(account.waitForExistence(timeout: 10))
        account.tap()
        XCTAssertTrue(app.staticTexts["Настройки приложения магазина"].waitForExistence(timeout: 10))
        // The notifications row shows the real permission; the language shortcut is gone
        // (the app is Russian-only, so iOS Settings has no such section for it).
        XCTAssertTrue(app.buttons["notifications-permission"].exists)
        XCTAssertFalse(app.buttons["Язык приложения"].exists)
    }
}
