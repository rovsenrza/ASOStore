import Foundation
import Testing
@testable import Storefront

/// The value shown on the «Подписка» row of the account sheet.
@Suite("Account subscription summary")
struct AccountSummaryTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
        return calendar
    }()

    /// 12:00 Moscow time, 11 November 2026.
    private var noon: Date {
        calendar.date(from: DateComponents(year: 2026, month: 11, day: 11, hour: 12))!
    }

    private func subscription(endsIn seconds: TimeInterval?, status: String = "ACTIVE") -> SubscriptionDTO {
        SubscriptionDTO(id: "s", plan: "standard", status: status, startsAt: noon.addingTimeInterval(-86_400 * 30), endsAt: seconds.map { noon.addingTimeInterval($0) })
    }

    private func summary(_ subscription: SubscriptionDTO?) -> (text: String, isProblem: Bool) {
        MembershipText.summary(subscription, now: noon, calendar: calendar)
    }

    @Test func anActiveOneNamesItsEndDate() {
        let result = summary(subscription(endsIn: 86_400 * 31))
        #expect(result.text == "Активна до 12 дек.")
        #expect(!result.isProblem)
    }

    @Test func anEndInAnotherYearCarriesTheYear() {
        let result = summary(subscription(endsIn: 86_400 * 60))
        #expect(result.text.hasPrefix("Активна до 10 янв. 2027"))
    }

    @Test func anUnlimitedOneHasNoDate() {
        #expect(summary(subscription(endsIn: nil)).text == "Активна")
    }

    @Test func anExpiredOneIsAProblem() {
        let result = summary(subscription(endsIn: -60))
        #expect(result.text == "Истекла")
        #expect(result.isProblem)
    }

    @Test func noSubscriptionOrACancelledOneIsPlainText() {
        #expect(summary(nil) == ("Не активирована", false))
        #expect(summary(subscription(endsIn: 86_400, status: "CANCELLED")) == ("Отменена", false))
    }
}
