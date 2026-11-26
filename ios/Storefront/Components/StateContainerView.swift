import SwiftUI

/// Renders every LoadState a screen can be in, with retry on each failure
/// (FULL_PLAN §11). Features supply only the loaded content. Copy and buttons follow redesign
/// spec §3.7: plain words that say what to do, a filled button for the way forward.
struct StateContainerView<Value: Sendable, Content: View>: View {
    /// What to show while loading, shaped like the content on its way.
    enum Skeleton {
        case rows
        case feed
    }

    let state: LoadState<Value>
    let retry: () -> Void
    var skeleton: Skeleton?
    @EnvironmentObject private var router: AppRouter
    @ViewBuilder let content: (Value) -> Content

    var body: some View {
        switch state {
        case .loading:
            switch skeleton {
            case .rows:
                SkeletonRows()
                    .padding(.horizontal, AppSpacing.standard)
            case .feed:
                FeedSkeleton()
            case nil:
                ProgressView("Загрузка…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .loaded(let value):
            content(value)
        case .empty:
            UnavailableView("Здесь пока пусто", systemImage: "tray")
        case .offline:
            unavailable("Нет сети", "wifi.slash", "Проверьте интернет и попробуйте ещё раз.")
        case .unauthorized:
            unavailable("Нужен вход", "person.crop.circle.badge.exclamationmark", "Войдите, чтобы продолжить.", offersSignIn: true)
        case .expired:
            unavailable("Сеанс истёк", "clock.badge.exclamationmark", "Войдите снова, чтобы продолжить.", offersSignIn: true)
        case .failed(let error):
            unavailable(
                "Не получилось загрузить",
                "exclamationmark.triangle",
                error.requestID.map { "Попробуйте позже. Код запроса: \($0)" } ?? "Попробуйте позже."
            )
        }
    }

    /// Signed-out states lead with «Войти» (the account sheet); retrying stays possible.
    private func unavailable(_ title: String, _ systemImage: String, _ description: String, offersSignIn: Bool = false) -> some View {
        UnavailableView(title: title, systemImage: systemImage, description: description) {
            if offersSignIn {
                VStack(spacing: AppSpacing.cozy) {
                    Button("Войти") { router.sheet = .account }
                        .buttonStyle(.capsule(.filled))
                        .accessibilityIdentifier("state-sign-in")
                    Button("Повторить", action: retry)
                        .buttonStyle(.capsule(.tinted))
                }
            } else {
                Button("Повторить", action: retry)
                    .buttonStyle(.capsule(.filled))
            }
        }
    }
}
