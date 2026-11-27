import XCTest

/// Мои приложения against the bundled API examples: the library's sections and the import entries.
final class ManagerUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func launch(tab: String? = nil, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-apiMode", "mock", "-resetCache"] + extra
        if let tab {
            app.launchArguments += ["-demoTab", tab]
        }
        app.launch()
        return app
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
}
