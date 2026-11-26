import SwiftUI

/// «Уведомления» in the account sheet: whether iOS lets the app say «готово к установке», and the
/// way to change it (the system prompt the first time, iOS Settings afterwards), plus the switch
/// that opens the install link as soon as a build is ready.
struct NotificationPermissionRow: View {
    @EnvironmentObject private var installations: InstallationCoordinator
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("autoOpenInstallLinks") private var autoOpen = true
    @State private var permission: NotificationPermission?

    var body: some View {
        Section {
            Button {
                Task { await change() }
            } label: {
                HStack(spacing: AppSpacing.compact) {
                    Text("Уведомления")
                        .foregroundStyle(Color.primary)
                    Spacer(minLength: AppSpacing.compact)
                    Text(value)
                        .foregroundStyle(permission == .notDetermined ? AppPalette.accent : Color.secondary)
                    // Once the system prompt has been answered, a tap leaves for iOS Settings.
                    if permission == .allowed || permission == .denied {
                        Image(systemName: "arrow.up.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .accessibilityHint(hint)
            .accessibilityIdentifier("notifications-permission")

            Toggle("Открывать установку сразу", isOn: $autoOpen)
        } footer: {
            Text(footer)
        }
        // Re-read on return from iOS Settings.
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            permission = await installations.notifier.permission()
        }
    }

    private var value: String {
        switch permission {
        case .allowed: "Включены"
        case .denied: "Выключены"
        case .notDetermined: "Включить"
        case nil: ""
        }
    }

    private var hint: String {
        permission == .notDetermined ? "Разрешить уведомления" : "Открыть настройки уведомлений iOS"
    }

    private var footer: String {
        let waiting = "Готовое приложение ждёт в «Моих приложениях», если выключено."
        return permission == .denied
            ? "Уведомления выключены в настройках iOS: нажмите «Уведомления», чтобы включить их. " + waiting
            : waiting
    }

    private func change() async {
        if permission == .notDetermined {
            permission = await installations.notifier.requestPermission()
        } else if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
            openURL(url)
        }
    }
}
