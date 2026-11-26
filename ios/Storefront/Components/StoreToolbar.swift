import SwiftUI

extension View {
    /// On each tab's root: a large title, the canvas background and the account button. The bar
    /// is the system's (glass on iOS 26, translucent before), so nothing here draws a background.
    func storeScreen(_ title: String) -> some View {
        navigationTitle(title)
            .navigationBarTitleDisplayMode(.large)
            .background(AppPalette.canvas)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    AccountToolbarButton()
                }
            }
    }
}

/// The account button in the navigation bar: a plain toolbar button with a symbol. iOS 26 draws
/// its glass circle; earlier systems draw a tinted glyph.
struct AccountToolbarButton: View {
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var session: SessionStore

    var body: some View {
        Button {
            router.sheet = .account
        } label: {
            Image(systemName: hasName ? "person.crop.circle.fill" : "person.crop.circle")
        }
        .accessibilityLabel("Аккаунт")
        .accessibilityIdentifier("account-button")
    }

    /// Signed in with a known name.
    private var hasName: Bool {
        session.user.map { !$0.name.isEmpty } ?? false
    }
}
