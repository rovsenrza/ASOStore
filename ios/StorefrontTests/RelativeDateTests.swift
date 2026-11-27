import Foundation
import Testing
@testable import Storefront

@Suite("Relative dates and counts")
struct RelativeDateTests {
    private static let calendar = AppDetailFormat.russianCalendar
    /// Midday, so adding whole days never crosses a calendar-day boundary by accident.
    private static let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 12))!

    private func short(daysAgo days: Int) -> String {
        let date = Self.calendar.date(byAdding: .day, value: -days, to: Self.now)!
        return RelativeDate.short(date, now: Self.now, calendar: Self.calendar)
    }

    @Test(arguments: [
        (0, "сегодня"), (1, "вчера"), (2, "2\u{00A0}дн.\u{00A0}назад"), (6, "6\u{00A0}дн.\u{00A0}назад"),
        (7, "1\u{00A0}нед.\u{00A0}назад"), (13, "1\u{00A0}нед.\u{00A0}назад"), (14, "2\u{00A0}нед.\u{00A0}назад"), (29, "4\u{00A0}нед.\u{00A0}назад"),
        (30, "1\u{00A0}мес.\u{00A0}назад"), (59, "1\u{00A0}мес.\u{00A0}назад"), (60, "2\u{00A0}мес.\u{00A0}назад"), (150, "5\u{00A0}мес.\u{00A0}назад"),
        (364, "11\u{00A0}мес.\u{00A0}назад"), (365, "больше\u{00A0}года\u{00A0}назад"), (1_000, "больше\u{00A0}года\u{00A0}назад"),
    ])
    func wording(days: Int, expected: String) {
        #expect(short(daysAgo: days) == expected)
    }

    @Test func aFutureDateReadsAsToday() {
        #expect(short(daysAgo: -3) == "сегодня")
    }

    @Test func daysAreCalendarDaysNotElapsedHours() {
        // 23:30 yesterday is one calendar day ago, though barely twelve hours have passed.
        let lateYesterday = Self.calendar.date(from: DateComponents(year: 2026, month: 11, day: 26, hour: 23, minute: 30))!
        let justAfterMidnight = Self.calendar.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 0, minute: 10))!
        #expect(RelativeDate.short(lateYesterday, now: justAfterMidnight, calendar: Self.calendar) == "вчера")
    }

    @Test(arguments: [
        (0, "0 приложений"), (1, "1 приложение"), (2, "2 приложения"), (4, "4 приложения"), (5, "5 приложений"),
        (11, "11 приложений"), (13, "13 приложений"), (21, "21 приложение"), (22, "22 приложения"),
        (111, "111 приложений"), (223, "223 приложения"),
    ])
    func appCountPlurals(count: Int, expected: String) {
        #expect(Plural.apps(count) == expected)
        #expect(CatalogView.count(count) == expected)
    }

    // MARK: Row meta lines

    private func app(version: String = "", updatedAt: Date? = nil, addedAt: Date? = nil) -> StoreApp {
        var app = StoreApp(id: "a", name: "A", subtitle: "", category: "", developer: "", systemImage: "app", artwork: .blue, installState: .get)
        app.version = version
        app.updatedAt = updatedAt
        app.addedAt = addedAt
        return app
    }

    @Test func updatedMetaSaysVersionAndAge() {
        let twoDaysAgo = Self.calendar.date(byAdding: .day, value: -2, to: Self.now)!
        #expect(AppRowMeta.updated.line(for: app(version: "3.4.0", updatedAt: twoDaysAgo), now: Self.now) == "Версия 3.4.0 · обновлено\u{00A0}2\u{00A0}дн.\u{00A0}назад")
        #expect(AppRowMeta.updated.line(for: app(version: "3.4.0"), now: Self.now) == "Версия 3.4.0")
        #expect(AppRowMeta.updated.line(for: app(updatedAt: twoDaysAgo), now: Self.now) == "Обновлено\u{00A0}2\u{00A0}дн.\u{00A0}назад")
        #expect(AppRowMeta.updated.line(for: app(), now: Self.now) == nil)
    }

    @Test func addedMetaSaysWhenTheListingAppeared() {
        let fiveDaysAgo = Self.calendar.date(byAdding: .day, value: -5, to: Self.now)!
        #expect(AppRowMeta.added.line(for: app(addedAt: fiveDaysAgo), now: Self.now) == "Добавлено\u{00A0}5\u{00A0}дн.\u{00A0}назад")
        #expect(AppRowMeta.added.line(for: app(), now: Self.now) == nil)
    }

    @Test func plainMetaIsEmptyOrTheText() {
        #expect(AppRowMeta.none.line(for: app(version: "1.0")) == nil)
        #expect(AppRowMeta.text("Загружено 30 сент.").line(for: app()) == "Загружено 30 сент.")
        #expect(AppRowMeta.text("").line(for: app()) == nil)
    }
}
