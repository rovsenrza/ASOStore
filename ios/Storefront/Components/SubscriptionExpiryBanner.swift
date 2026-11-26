import SwiftUI

/// A compact reminder that the subscription is about to end (or has), with «Продлить».
/// Closing it hides it for the rest of the day, here and in the account sheet alike.
struct SubscriptionExpiryBanner: View {
    @EnvironmentObject private var session: SessionStore
    @Environment(\.apiClient) private var apiClient
    @Environment(\.openURL) private var openURL
    @AppStorage(SubscriptionExpiryNotice.dismissedAtKey) private var dismissedAt = 0.0

    var body: some View {
        if let notice {
            InlineBanner(
                tone: notice.isExpired ? .critical : .warning,
                systemImage: notice.isExpired ? "exclamationmark.circle.fill" : "clock.badge.exclamationmark",
                title: notice.title,
                message: notice.detail,
                onDismiss: {
                    withAnimation(Motion.state) { dismissedAt = Date.now.timeIntervalSinceReferenceDate }
                }
            ) {
                Button("Продлить") {
                    if let url = apiClient.environment.renewURL { openURL(url) }
                }
                .buttonStyle(.capsule(.filled))
                .accessibilityIdentifier("subscription-renew")
            }
            .transition(.opacity)
        }
    }

    private var notice: SubscriptionExpiryNotice? {
        let closed = dismissedAt > 0 ? Date(timeIntervalSinceReferenceDate: dismissedAt) : nil
        guard !SubscriptionExpiryNotice.isDismissed(at: closed) else { return nil }
        return SubscriptionExpiryNotice(subscription: session.user?.subscription)
    }
}
