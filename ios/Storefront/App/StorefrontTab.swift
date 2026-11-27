enum StorefrontTab: String, Hashable {
    case home
    /// Every app in one list, narrowed by kind (games or apps), category and order.
    case catalog
    case manager
    case search
}

/// Sheets opened from the account button on every tab.
enum StoreSheet: String, Identifiable {
    case account
    /// No longer a sheet (redesign spec §4.7): presenting it selects «Мои» and clears the sheet, so
    /// `-demoTab notifications` and any old call site still land somewhere useful.
    case notifications

    var id: String { rawValue }
}
