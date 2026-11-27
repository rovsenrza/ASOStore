import Foundation

/// How an edit treats the clone's icon.
nonisolated enum CloneIconChange: Equatable, Sendable {
    case keep
    /// Back to the original app's icon (`reset_icon`).
    case reset
    /// A new square PNG, 180 to 4096 px, at most 5 MB.
    case replace(Data)

    var isChange: Bool { self != .keep }
}
