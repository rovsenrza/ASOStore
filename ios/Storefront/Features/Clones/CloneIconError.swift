import Foundation

enum CloneIconError: Error, Equatable {
    case tooSmall
    case unreadable

    var message: String {
        switch self {
        case .tooSmall: "Картинка слишком маленькая. Нужна от 180 × 180."
        case .unreadable: "Не удалось открыть картинку. Выберите другую."
        }
    }
}
