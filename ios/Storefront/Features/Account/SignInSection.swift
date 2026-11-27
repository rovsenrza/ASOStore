import SwiftUI

/// In-app sign-in, a fallback to the web flow (IMPLEMENTATION_PLAN P2-IOS-01).
struct SignInSection: View {
    @EnvironmentObject private var session: SessionStore
    @Environment(\.apiClient) private var apiClient
    @State private var email = ""
    @State private var password = ""
    @State private var isSubmitting = false
    @State private var error: APIError?
    @State private var portalURL: URL?
    @EnvironmentObject private var router: AppRouter
    @State private var handoff = PortalHandoff()

    var body: some View {
        if session.state == .expired {
            Section {
                Label("Сеанс истёк. Войдите снова.", systemImage: "clock.badge.exclamationmark")
                    .font(.rowSubtitle)
                    .foregroundStyle(AppPalette.warning)
            }
        }

        // The site hand-off is the main path (one tap, no password), so it leads.
        if let portalURL {
            Section {
                VStack(alignment: .leading, spacing: AppSpacing.cozy) {
                    Button("Войти через сайт") {
                        Task {
                            guard let url = await handoff.claimLink(portalURL: portalURL) else { return }
                            await router.handle(url, session: session)
                        }
                    }
                    .buttonStyle(.capsule(.filled, size: .large))

                    Text("Откроется Safari. Пароль вводить не нужно, если вы уже вошли на сайте.")
                        .font(.meta)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, AppSpacing.compact)
            } header: {
                Text("Вход")
            }
        }

        Section {
            TextField("Эл. почта", text: $email)
                .textContentType(.username)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            SecureField("Пароль", text: $password)
                .textContentType(.password)

            if let error {
                Text(message(for: error))
                    .font(.meta)
                    .foregroundStyle(AppPalette.negative)
            }

            Button {
                Task { await submit() }
            } label: {
                if isSubmitting {
                    ProgressView()
                        .tint(portalURL == nil ? AppPalette.onAccent : AppPalette.accent)
                } else {
                    Text("Войти")
                }
            }
            .buttonStyle(.capsule(portalURL == nil ? .filled : .tinted, size: .large))
            .padding(.vertical, AppSpacing.compact)
            .disabled(email.isEmpty || password.isEmpty || isSubmitting)
        } header: {
            Text(portalURL == nil ? "Вход" : "или по почте и паролю")
        } footer: {
            if let portalURL {
                Text("Нет аккаунта? [Создайте его на сайте](\(portalURL.appending(path: "register.html").absoluteString)).")
            }
        }
        .task {
            portalURL = try? apiClient.environment.portalURL
        }
    }

    private func submit() async {
        isSubmitting = true
        error = nil
        defer { isSubmitting = false }

        do {
            try await session.signIn(email: email, password: password)
            password = ""
        } catch let apiError as APIError {
            error = apiError
        } catch {
            self.error = APIError(code: .internal)
        }
    }

    private func message(for error: APIError) -> String {
        switch error.code {
        case .invalidCredentials: "Неверная эл. почта или пароль."
        case .accountSuspended: "Аккаунт заблокирован. Обратитесь в поддержку."
        case .rateLimited: "Слишком много попыток. Подождите минуту."
        case .offline, .networkError: "Нет связи с сервером. Проверьте интернет."
        default: error.message.isEmpty ? "Не удалось войти. Повторите позже." : error.message
        }
    }
}

#Preview {
    List { SignInSection() }
        .previewEnvironment()
}
