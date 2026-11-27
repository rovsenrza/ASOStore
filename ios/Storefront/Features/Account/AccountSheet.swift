import SwiftUI

/// Account, opened from the person button on every tab (redesign spec §4.8). A system grouped
/// `List`: structure and copy only, no chrome of ours.
struct AccountSheet: View {
    @EnvironmentObject private var session: SessionStore
    @Environment(\.apiClient) private var apiClient
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @AppStorage(SubscriptionExpiryNotice.dismissedAtKey) private var noticeDismissedAt = 0.0
    @State private var portalURL: URL?
    @ScaledMetric(relativeTo: .title2) private var avatarSize = 56.0

    var body: some View {
        NavigationStack {
            List {
                switch session.state {
                case .restoring:
                    Section { ProgressView("Проверяем вход…") }
                case .signedOut, .expired:
                    SignInSection()
                case .unverified:
                    Section {
                        VStack(alignment: .leading, spacing: AppSpacing.cozy) {
                            Label("Нет связи с сервером. Данные аккаунта обновятся, когда связь появится.", systemImage: "wifi.slash")
                                .font(.rowSubtitle)
                                .foregroundStyle(.secondary)
                            Button("Повторить") { Task { await session.restore() } }
                                .buttonStyle(.capsule(.tinted))
                        }
                        .padding(.vertical, AppSpacing.compact)
                    }
                case .signedIn(let user):
                    if showsExpiryBanner(user) {
                        Section {
                            SubscriptionExpiryBanner()
                                .listRowInsets(EdgeInsets())
                                .listRowBackground(Color.clear)
                        }
                    }
                    Section {
                        NavigationLink {
                            AccountDetailView(user: user)
                        } label: {
                            accountRow(user)
                        }
                        .accessibilityIdentifier("account-details")
                    }
                    Section {
                        NavigationLink {
                            SubscriptionView(subscription: user.subscription, portalURL: portalURL)
                        } label: {
                            subscriptionRow(user.subscription)
                        }
                    }
                }

                NotificationPermissionRow()

                Section {
                    NavigationLink("Данные и хранилище") { DataStorageView(portalURL: portalURL) }
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    } label: {
                        ExternalRowLabel(title: "Настройки iOS")
                    }
                }

                if let portalURL {
                    Section("Помощь") {
                        AccountLinkRow(title: "Поддержка", url: portalURL.appending(path: "support.html"))
                        AccountLinkRow(title: "Восстановление Ru App Store", url: portalURL.appending(path: "install.html"))
                        AccountLinkRow(title: "Конфиденциальность", url: portalURL.appending(path: "privacy.html"))
                    }
                }

                Section {
                    HStack(spacing: AppSpacing.compact) {
                        BrandMark(size: IconSize.inline)
                            .accessibilityHidden(true)
                        Text("Ru App Store \(Self.versionText)")
                            .font(.meta)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .combine)
                    .listRowBackground(Color.clear)
                }
            }
            .navigationTitle("Аккаунт")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .refreshable { await session.refreshUser() }
            .task { portalURL = try? apiClient.environment.portalURL }
        }
    }

    /// «1.8 (42)».
    private static var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(version) (\($0))" } ?? version
    }

    /// Same rule as the banner itself, so the list has no empty section when it is hidden.
    private func showsExpiryBanner(_ user: MeDTO) -> Bool {
        let closed = noticeDismissedAt > 0 ? Date(timeIntervalSinceReferenceDate: noticeDismissedAt) : nil
        return SubscriptionExpiryNotice(subscription: user.subscription) != nil && !SubscriptionExpiryNotice.isDismissed(at: closed)
    }

    private func accountRow(_ user: MeDTO) -> some View {
        HStack(spacing: AppSpacing.cozy) {
            Text(user.name.prefix(1).uppercased())
                .font(.title2.weight(.semibold))
                .foregroundStyle(AppPalette.onAccent)
                .frame(width: avatarSize, height: avatarSize)
                .background(AppPalette.accentFill, in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: AppSpacing.tight) {
                Text(user.name)
                    .font(.rowTitle)
                Text(user.email)
                    .font(.rowSubtitle)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, AppSpacing.tight)
        .accessibilityElement(children: .combine)
    }

    private func subscriptionRow(_ subscription: SubscriptionDTO?) -> some View {
        let summary = MembershipText.summary(subscription)
        return LabeledContent {
            Text(summary.text)
                .foregroundStyle(summary.isProblem ? AppPalette.negative : Color.secondary)
        } label: {
            Text("Подписка")
        }
    }
}

/// A row that leaves the app: title in `.primary`, `arrow.up.right` in `.secondary`.
struct ExternalRowLabel: View {
    let title: String
    var isDestructive = false

    var body: some View {
        HStack(spacing: AppSpacing.cozy) {
            Text(title)
                .foregroundStyle(isDestructive ? AppPalette.negative : Color.primary)
            Spacer(minLength: AppSpacing.cozy)
            Image(systemName: "arrow.up.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.secondary)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }
}

/// An external link row (opens in Safari).
struct AccountLinkRow: View {
    let title: String
    let url: URL
    var isDestructive = false

    var body: some View {
        Link(destination: url) {
            ExternalRowLabel(title: title, isDestructive: isDestructive)
        }
    }
}

/// Членство and Устройство.
struct AccountDetailView: View {
    let user: MeDTO
    @EnvironmentObject private var session: SessionStore
    @Environment(\.apiClient) private var apiClient
    @Environment(\.dismiss) private var dismiss
    @State private var status: LoadState<StorefrontStatusDTO> = .loading
    @State private var copied = false
    /// Bumped on every copy, so the 2 s reset restarts when the button is pressed again.
    @State private var copyStamp = 0
    @State private var confirmsSignOut = false

    var body: some View {
        List {
            Section("Профиль") {
                LabeledContent("Имя", value: user.name)
                LabeledContent("Эл. почта", value: user.email)
            }

            Section("Членство") {
                LabeledContent("План", value: user.subscription?.plan ?? "—")
                LabeledContent("Статус", value: MembershipText.status(user.subscription))
                LabeledContent("Действует до", value: MembershipText.until(user.subscription))
            }

            Section("Устройство") {
                switch status {
                case .loading:
                    ProgressView()
                case .loaded(let value):
                    if let device = value.device {
                        if let hint = device.udidHint {
                            LabeledContent("Это устройство", value: "Оканчивается на \(hint.suffix(4))")
                        }
                        LabeledContent("Регистрация", value: MembershipText.registration(device.registration?.status))
                        Button(copied ? "Код скопирован" : "Копировать код для поддержки") {
                            UIPasteboard.general.string = device.id
                            copied = true
                            copyStamp += 1
                        }
                    } else {
                        Text("Устройство ещё не зарегистрировано. Откройте сайт в Safari на этом iPhone.")
                            .foregroundStyle(.secondary)
                    }
                default:
                    Button("Не удалось загрузить · повторить") { Task { await load() } }
                }
            }

            Section {
                Button("Выйти", role: .destructive) {
                    confirmsSignOut = true
                }
                .foregroundStyle(AppPalette.negative)
                .accessibilityIdentifier("sign-out")
                .confirmationDialog("Выйти из аккаунта?", isPresented: $confirmsSignOut, titleVisibility: .visible) {
                    Button("Выйти", role: .destructive) {
                        Task {
                            await session.signOut()
                            dismiss()
                        }
                    }
                    Button("Отмена", role: .cancel) {}
                } message: {
                    Text("Установленные приложения останутся на iPhone. Чтобы устанавливать и обновлять их, нужно будет войти снова.")
                }
            }
        }
        .navigationTitle("Аккаунт")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        // «Код скопирован» goes back to the plain label after 2 seconds.
        .task(id: copyStamp) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
        }
    }

    private func load() async {
        do {
            status = .loaded(try await apiClient.get("/storefront/status", as: StorefrontStatusDTO.self).data)
        } catch is CancellationError {
            // Leaving the screen cancels the request; that is not a failure.
        } catch {
            status = LoadState(error: error)
        }
    }
}

struct SubscriptionView: View {
    let subscription: SubscriptionDTO?
    var portalURL: URL?

    var body: some View {
        List {
            Section {
                LabeledContent("План", value: subscription?.plan ?? "—")
                LabeledContent("Статус", value: MembershipText.status(subscription))
                LabeledContent("Действует до", value: MembershipText.until(subscription))
            } footer: {
                Text("Покупка разовая, без автопродления. Продлить доступ можно на сайте, на странице «Купить доступ».")
            }
            if let portalURL {
                Section {
                    AccountLinkRow(title: subscription == nil ? "Купить доступ" : "Продлить", url: portalURL.appending(path: "buy.html"))
                }
            }
        }
        .navigationTitle("Подписка")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct DataStorageView: View {
    let portalURL: URL?
    @State private var cleared = false

    var body: some View {
        List {
            Section {
                Button(cleared ? "Кэш очищен" : "Очистить кэш каталога") {
                    ResponseCache.catalog.clear()
                    cleared = true
                }
                .disabled(cleared)
            } footer: {
                Text("Кэш позволяет смотреть каталог без сети. После очистки он заполнится снова.")
            }
            if let portalURL {
                Section {
                    AccountLinkRow(title: "Скачать мои данные", url: portalURL.appending(path: "account.html"))
                    AccountLinkRow(title: "Удалить аккаунт", url: portalURL.appending(path: "account.html"), isDestructive: true)
                } footer: {
                    Text("Экспорт и удаление данных выполняются в аккаунте на сайте.")
                }
            }
            #if DEBUG
            DiagnosticsSection()
            #endif
        }
        .navigationTitle("Данные и хранилище")
        .navigationBarTitleDisplayMode(.inline)
    }
}

enum MembershipText {
    /// Backend `SubscriptionStatus`: ACTIVE or CANCELLED. An active one whose end date has
    /// passed has run out; statuses newer than this build are not called «Истекла».
    static func status(_ subscription: SubscriptionDTO?, now: Date = .now) -> String {
        guard let subscription else { return "Не активирована" }
        let hasEnded = subscription.endsAt.map { $0 < now } ?? false
        switch subscription.status {
        case "ACTIVE": return hasEnded ? "Истекла" : "Активна"
        case "CANCELLED": return "Отменена"
        default: return hasEnded ? "Истекла" : "Неактивна"
        }
    }

    /// The value of the «Подписка» row in the account sheet: «Активна до 12 дек.», «Истекла»,
    /// «Отменена», «Не активирована». `isProblem` paints it in the negative colour.
    static func summary(_ subscription: SubscriptionDTO?, now: Date = .now, calendar: Calendar = .current) -> (text: String, isProblem: Bool) {
        let status = status(subscription, now: now)
        switch status {
        case "Активна":
            guard let end = subscription?.endsAt else { return (status, false) }
            return ("\(status) до \(shortDate(end, now: now, calendar: calendar))", false)
        case "Истекла":
            return (status, true)
        default:
            return (status, false)
        }
    }

    /// «12 дек.», with the year when it is not the current one.
    private static func shortDate(_ date: Date, now: Date, calendar: Calendar) -> String {
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        var style = Date.FormatStyle().day().month(.abbreviated).locale(Locale(identifier: "ru_RU"))
        if !sameYear { style = style.year() }
        style.timeZone = calendar.timeZone
        return date.formatted(style)
    }

    static func until(_ subscription: SubscriptionDTO?) -> String {
        guard let subscription else { return "—" }
        return subscription.endsAt?.formatted(date: .long, time: .omitted) ?? "Без ограничения"
    }

    static func registration(_ status: String?) -> String {
        switch status {
        case "ELIGIBLE": "Зарегистрировано"
        case "APPLE_PENDING", "ENROLLED": "Регистрируется"
        case "QUOTA_BLOCKED", "NO_ELIGIBLE_TEAM": "Временно недоступна"
        case "APPLE_FAILED": "Ошибка регистрации"
        case "DISABLED": "Отключено"
        default: "Ожидает подключения"
        }
    }
}

#Preview {
    AccountSheet()
        .previewEnvironment()
}
