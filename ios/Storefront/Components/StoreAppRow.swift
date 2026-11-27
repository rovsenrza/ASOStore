import SwiftUI

/// What a row says under its subtitle (redesign spec §3.2).
enum AppRowMeta: Hashable {
    case none
    /// «Версия 3.4.0 · обновлено 2 дн. назад».
    case updated
    /// «Добавлено 5 дн. назад».
    case added
    case text(String)

    /// The line for `app`; nil when the app has nothing to say.
    func line(for app: StoreApp, now: Date = .now) -> String? {
        switch self {
        case .none:
            return nil
        case .text(let text):
            return text.isEmpty ? nil : text
        case .updated:
            let date = app.updatedAt.map { RelativeDate.short($0, now: now) }
            switch (app.version.isEmpty, date) {
            case (false, let date?): return "Версия \(app.version) · обновлено\u{00A0}\(date)"
            case (false, nil): return "Версия \(app.version)"
            case (true, let date?): return "Обновлено\u{00A0}\(date)"
            case (true, nil): return nil
            }
        case .added:
            return app.addedAt.map { "Добавлено\u{00A0}\(RelativeDate.short($0, now: now))" }
        }
    }
}

/// One app in a list: icon, name, subtitle (or the live status) and the install capsule. The
/// icon is what the app page zooms out of.
struct StoreAppRow: View {
    let app: StoreApp
    /// Names the list, so the same app in two lists zooms from the right one.
    var source = "list"
    var meta: AppRowMeta = .none
    @Environment(\.zoomNamespace) private var zoom
    @EnvironmentObject private var installations: InstallationCoordinator

    init(app: StoreApp, source: String = "list", meta: AppRowMeta = .none) {
        self.app = app
        self.source = source
        self.meta = meta
    }

    private var route: AppRoute { AppRoute(app, from: source) }

    var body: some View {
        AppRowLayout(
            title: app.name,
            subtitle: app.subtitle.isEmpty ? app.category : app.subtitle,
            status: RowStatus.live(for: installations.state(for: app)),
            meta: meta.line(for: app)
        ) {
            AppIconView(app: app, size: IconSize.row)
                .zoomSource(route, in: zoom)
        } trailing: {
            AppActionButton(app: app)
        }
        .opens(route)
    }
}
