import SwiftUI

/// The one install button, used on every screen (redesign spec §3.1). Presentational: it draws
/// an `InstallState` and calls `action`; `AppActionButton` binds it to an app and the
/// coordinator, clone rows use it directly.
///
/// Two looks, one shape (capsule): tinted (`fill`, `accent` text) and filled (`accentFill`,
/// `onAccent` text). In lists the button is tinted so the icons lead; it is filled only when the
/// customer's tap is what the process is waiting for. On the app page the main action is filled.
struct InstallButton: View {
    enum Size { case compact, large }

    let state: InstallState
    var size: Size = .compact
    var isBusy = false
    /// The app or clone name, for VoiceOver.
    let subject: String
    /// True only when the caller can launch the app.
    var canOpen = false
    let action: () -> Void

    @Environment(\.installButtonOnSurface) private var onSurface
    @Environment(\.installButtonFilled) private var forceFilled
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var compactHeight = 32.0
    @ScaledMetric(relativeTo: .subheadline) private var compactMinWidth = 92.0

    init(
        state: InstallState,
        size: Size = .compact,
        isBusy: Bool = false,
        subject: String,
        canOpen: Bool = false,
        action: @escaping () -> Void
    ) {
        self.state = state
        self.size = size
        self.isBusy = isBusy
        self.subject = subject
        self.canOpen = canOpen
        self.action = action
    }

    private var presentation: Presentation {
        Presentation(state: state, size: size, canOpen: canOpen)
    }

    var body: some View {
        Group {
            if case .preparing(let progress) = state {
                preparing(progress)
                    .transition(Self.swapTransition)
            } else {
                button
                    .transition(Self.swapTransition)
            }
        }
        .animation(Motion.state, value: presentation.showsProgress)
    }

    // MARK: Button

    private var button: some View {
        let look = presentation
        return Button {
            // A busy button keeps its look but ignores taps (VoiceOver activation included).
            if !isBusy { action() }
        } label: {
            label(look)
        }
        .buttonStyle(CapsuleButtonStyle(
            kind: look.look == .filled || (forceFilled && look.isEnabled) ? .filled : .tinted,
            size: size == .large ? .large : .compact,
            textColor: forceFilled && look.isEnabled ? .white : (onSurface && look.look != .filled ? AppPalette.brandDeep : look.foreground.color),
            disabledOpacity: look.foreground == .tertiary ? 1 : 0.45,
            background: onSurface ? Color.white : nil
        ))
        .disabled(!look.isEnabled)
        .allowsHitTesting(!isBusy)
        .accessibilityLabel("\(look.label) \(subject)")
        .accessibilityValue(isBusy ? "Загрузка" : "")
        .accessibilityHint(Self.hint(for: state))
    }

    @ViewBuilder
    private func label(_ look: Presentation) -> some View {
        switch size {
        case .compact:
            // The label keeps its width while the spinner replaces it: the row does not reflow.
            Text(look.label)
                .opacity(isBusy ? 0 : 1)
                .overlay {
                    if isBusy { spinner(look).controlSize(.small) }
                }
        case .large:
            HStack(spacing: AppSpacing.compact) {
                if isBusy {
                    spinner(look)
                } else if let symbol = look.symbol {
                    Image(systemName: symbol)
                        .accessibilityHidden(true)
                }
                Text(look.label)
            }
        }
    }

    private func spinner(_ look: Presentation) -> some View {
        ProgressView()
            .tint(look.look == .filled ? AppPalette.onAccent : AppPalette.accent)
    }

    // MARK: Preparing

    @ViewBuilder
    private func preparing(_ progress: Double?) -> some View {
        switch size {
        case .compact:
            SmoothedProgress(progress: progress) { shown, stage in
                ProgressRing(progress: shown, lineWidth: 3)
                    .frame(width: 24, height: 24)
                    // The same slot as the button, so the row does not reflow.
                    .frame(minWidth: compactMinWidth, minHeight: compactHeight, alignment: dynamicTypeSize.stacksRows ? .leading : .center)
                    .frame(minHeight: 44)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Подготовка \(subject)")
                    .accessibilityValue("\(stage.title), \(Int(shown * 100)) %")
            }
        case .large:
            InstallProgressBar(progress: progress, subject: subject)
                .frame(maxWidth: .infinity, minHeight: 50)
        }
    }

    /// The button and its progress replace each other with a fade and a slight scale.
    private static var swapTransition: AnyTransition {
        .opacity.combined(with: .scale(scale: 0.92))
    }

    /// VoiceOver hint: why the button does what it does, where the label alone does not say.
    static func hint(for state: InstallState) -> String {
        switch state {
        case .notEligible(let reason): EligibilityPrompt(reason: reason).explanation
        case .unavailable: "Приложение сейчас недоступно для установки."
        case .delivered: "Приложение уже загружалось. Если его нет на экране «Домой», установите снова."
        default: ""
        }
    }
}

extension EnvironmentValues {
    /// The button sits on a `surface` card: tinted buttons use `canvas` behind the label, because
    /// the translucent `fill` over `surface` gives the accent text only 4.0:1 in dark mode.
    @Entry var installButtonOnSurface = false
    /// The app page header: the App Store draws its install capsule filled.
    @Entry var installButtonFilled = false
}

// MARK: - Presentation

extension InstallButton {
    /// What a state looks like: a pure function of the inputs, so the whole table of redesign
    /// spec §3.1 is unit-tested without a view.
    struct Presentation: Equatable {
        enum Look: Equatable {
            /// `fill` background, accent (or muted) text.
            case tinted
            /// `accentFill` background, `onAccent` text.
            case filled
            /// No background (the progress ring takes the button's slot).
            case plain
        }

        enum Foreground: Equatable {
            case accent, onAccent, secondary, tertiary

            var color: Color? {
                switch self {
                // Accent and onAccent follow from the look; only the muted states override it.
                case .accent, .onAccent: nil
                case .secondary: .secondary
                case .tertiary: Color(.tertiaryLabel)
                }
            }
        }

        let label: String
        /// Leading symbol; only the large button shows it.
        let symbol: String?
        let look: Look
        let foreground: Foreground
        /// Whether a tap does something. A button that explains itself (`Ожидание`, `Недоступно`
        /// under `.notEligible`) is enabled; a spinner-in-slot and `.unavailable` are not.
        let isEnabled: Bool
        /// The state is shown as progress instead of a button.
        let showsProgress: Bool

        /// `prompt` is the eligibility prompt for a `.notEligible` state; derived from the
        /// state's reason when not given.
        init(state: InstallState, size: Size, canOpen: Bool = false, prompt: EligibilityPrompt? = nil) {
            let large = size == .large
            func make(_ label: String, symbol: String? = nil, filledWhenLarge: Bool, filled: Bool = false, foreground: Foreground = .accent, isEnabled: Bool = true) -> Self {
                let isFilled = filled || (large && filledWhenLarge)
                return Self(
                    label: label,
                    symbol: large ? symbol : nil,
                    look: isFilled ? .filled : .tinted,
                    foreground: isFilled ? .onAccent : foreground,
                    isEnabled: isEnabled,
                    showsProgress: false
                )
            }

            switch state {
            case .get:
                self = make("Получить", symbol: "arrow.down", filledWhenLarge: true)
            case .updateAvailable:
                self = make("Обновить", symbol: "arrow.triangle.2.circlepath", filledWhenLarge: true)
            case .preparing:
                self = Self(label: "Подготовка", symbol: nil, look: .plain, foreground: .accent, isEnabled: false, showsProgress: true)
            case .readyToInstall:
                // The customer's tap is what the process waits for: filled everywhere.
                self = make("Установить", symbol: "arrow.down.circle.fill", filledWhenLarge: true, filled: true)
            case .delivered:
                if canOpen {
                    self = make("Открыть", filledWhenLarge: true)
                } else {
                    self = make(large ? "Установить снова" : "Заново", symbol: "arrow.down", filledWhenLarge: false)
                }
            case .failed:
                self = make("Повторить", symbol: "arrow.clockwise", filledWhenLarge: false)
            case .notEligible(let reason):
                switch prompt ?? EligibilityPrompt(reason: reason) {
                case .signIn:
                    self = make("Войти", filledWhenLarge: true)
                case .renew:
                    self = make("Продлить", filledWhenLarge: true)
                case .waiting:
                    self = make("Ожидание", symbol: "clock", filledWhenLarge: false, foreground: .secondary)
                case .blocked:
                    self = make("Недоступно", filledWhenLarge: false, foreground: .secondary)
                }
            case .unavailable:
                self = make("Недоступно", filledWhenLarge: false, foreground: .tertiary, isEnabled: false)
            }
        }

        private init(label: String, symbol: String?, look: Look, foreground: Foreground, isEnabled: Bool, showsProgress: Bool) {
            self.label = label
            self.symbol = symbol
            self.look = look
            self.foreground = foreground
            self.isEnabled = isEnabled
            self.showsProgress = showsProgress
        }
    }
}
