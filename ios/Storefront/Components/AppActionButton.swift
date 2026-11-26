import SwiftUI

/// The install CTA bound to an app. Rendered only from backend state — the catalog's
/// `installState`, or the live installation the coordinator is following; tapping never changes
/// the state locally (FULL_PLAN §11). The drawing is `InstallButton`'s (redesign spec §3.1).
///
/// When the server says this user or device cannot install yet, the button says what to
/// do about it instead of a dead «Недоступно»: «Войти», «Продлить», or an explanation on tap.
struct AppActionButton: View {
    enum Style {
        /// In lists, shelves and bars: a capsule.
        case compact
        /// Full width on the app page; preparation shows its steps.
        case large

        /// Deprecated: use `.compact`. Removed in package 6.
        static var standard: Style { .compact }
        /// Deprecated: use `.compact`. Removed in package 6.
        static var overImage: Style { .compact }
        /// Deprecated: use `.large`. Removed in package 6.
        static var prominent: Style { .large }
    }

    let app: StoreApp
    var style: Style
    @EnvironmentObject private var installations: InstallationCoordinator
    @EnvironmentObject private var router: AppRouter
    @Environment(\.apiClient) private var apiClient
    @Environment(\.openURL) private var openURL
    @State private var showsExplanation = false

    init(app: StoreApp, style: Style = .compact) {
        self.app = app
        self.style = style
    }

    private var state: InstallState {
        installations.state(for: app)
    }

    /// Why the server will not let this user or device install yet, and what to offer instead.
    private var prompt: EligibilityPrompt? {
        if case .notEligible(let reason) = state { EligibilityPrompt(reason: reason) } else { nil }
    }

    /// A prepare or authorize request for this app is on its way: no second tap.
    private var isBusy: Bool {
        installations.isBusy(app.id)
    }

    var body: some View {
        VStack(spacing: AppSpacing.compact) {
            InstallButton(
                state: state,
                size: style == .large ? .large : .compact,
                isBusy: isBusy,
                subject: app.name,
                // Opening an installed app needs a URL scheme the backend does not send yet.
                canOpen: false,
                action: tap
            )
            .alert(prompt?.alertTitle ?? "", isPresented: $showsExplanation) {
                Button("Подробнее") { router.sheet = .account }
                Button("OK", role: .cancel) {}
            } message: {
                Text(prompt?.explanation ?? "")
            }

            // The app page has room to say why; lists explain on tap.
            if style == .large, let note {
                Text(note)
                    .font(.meta)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }
        }
        .modifier(OutcomeFeedback(phase: Phase(state)))
    }

    private func tap() {
        switch prompt {
        case .signIn?:
            router.sheet = .account
        case .renew?:
            if let url = apiClient.environment.renewURL { openURL(url) }
        case .waiting?, .blocked?:
            showsExplanation = true
        case nil:
            Task { await installations.act(on: app) }
        }
    }

    /// One line under the full-width button when the app cannot be installed right now.
    private var note: String? {
        switch state {
        case .notEligible: prompt?.explanation
        case .unavailable: "Приложение сейчас недоступно для установки."
        default: nil
        }
    }
}

/// The CTA's coarse state: what the haptics key on (progress changes are not transitions).
private enum Phase: Equatable {
    case idle, preparing, ready, failed

    init(_ state: InstallState) {
        switch state {
        case .preparing: self = .preparing
        case .readyToInstall: self = .ready
        case .failed: self = .failed
        default: self = .idle
        }
    }
}

/// Success or error haptic as an installation finishes; silent on iOS 16.
private struct OutcomeFeedback: ViewModifier {
    let phase: Phase

    func body(content: Content) -> some View {
        if #available(iOS 17, *) {
            content.sensoryFeedback(trigger: phase) { old, new in
                switch (old, new) {
                case (.preparing, .ready): .success
                case (_, .failed): .error
                default: nil
                }
            }
        } else {
            content
        }
    }
}
