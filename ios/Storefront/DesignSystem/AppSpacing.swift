/// Spacing scale (redesign spec §2.3). Section rhythm on every screen: `generous` between
/// sections, `cozy` between a section header and its content.
enum AppSpacing {
    /// Title to subtitle inside a row.
    static let tight = 4.0
    /// Row vertical padding, chip gap.
    static let compact = 8.0
    /// Icon to text, section header to content, card inner gaps.
    static let cozy = 12.0
    /// Screen side margin, card padding.
    static let standard = 16.0
    /// Between blocks inside a section.
    static let section = 24.0
    /// Between sections, bottom of every scroll view.
    static let generous = 32.0
}
