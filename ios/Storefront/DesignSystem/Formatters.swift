import Foundation

/// «2 дн. назад»: the short relative dates shelves and rows show (redesign spec §3.11).
nonisolated enum RelativeDate {
    /// «сегодня», «вчера», «2 дн. назад», «3 нед. назад», «5 мес. назад», «больше года назад».
    /// The words of one phrase are joined by no-break spaces, so a row's meta line never wraps in
    /// the middle of it («обновлено 2 / мес. назад»).
    /// Counted in calendar days, like `AppDetailFormat.age`; a date in the future is a clock that
    /// is off, not a prediction, so it reads «сегодня».
    static func short(_ date: Date, now: Date = .now, calendar: Calendar = AppDetailFormat.russianCalendar) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        switch days {
        case ...0: return "сегодня"
        case 1: return "вчера"
        case 2...6: return "\(days)\u{00A0}дн.\u{00A0}назад"
        case 7...29: return "\(days / 7)\u{00A0}нед.\u{00A0}назад"
        case 30...364: return "\(min(11, days / 30))\u{00A0}мес.\u{00A0}назад"
        default: return "больше\u{00A0}года\u{00A0}назад"
        }
    }
}

/// Russian plural forms of the nouns the catalog counts.
nonisolated enum Plural {
    /// «223 приложения».
    static func apps(_ count: Int) -> String {
        "\(count) \(AppDetailFormat.plural(count, one: "приложение", few: "приложения", many: "приложений"))"
    }
}
