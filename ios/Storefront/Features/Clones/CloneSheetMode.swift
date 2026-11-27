import Foundation

/// What the clone sheet is for.
enum CloneSheetMode: Identifiable {
    case create
    case edit(AppClone)

    var id: String {
        switch self {
        case .create: "create"
        case .edit(let clone): "edit-\(clone.id)"
        }
    }
}
