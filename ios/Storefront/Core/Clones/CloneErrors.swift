import Foundation

extension ErrorCode {
    /// The app is not installed on this device, so it cannot be cloned (409).
    nonisolated static let appNotInstalled = ErrorCode(rawValue: "APP_NOT_INSTALLED")
    /// The app cannot be cloned (409).
    nonisolated static let cloneUnsupported = ErrorCode(rawValue: "CLONE_UNSUPPORTED")
    /// Clones are switched off on the server (404).
    nonisolated static let clonesDisabled = ErrorCode(rawValue: "CLONES_DISABLED")
}

/// Russian wording for what can go wrong with a clone.
nonisolated enum CloneError {
    static let fallback = "Не получилось создать клон. Попробуйте ещё раз."
    static let saveFallback = "Не получилось сохранить изменения. Попробуйте ещё раз."
    static let removeFallback = "Не получилось убрать клон. Попробуйте ещё раз."
    static let installFallback = "Не получилось установить клон. Попробуйте ещё раз."

    /// Line for the sheet or the section. 422 shows the server's field messages; `fallback` says
    /// what failed for an error with no wording of its own.
    static func message(for error: APIError, fallback: String = CloneError.fallback) -> String {
        switch error.code {
        case .appNotInstalled:
            return "Сначала установите приложение на это устройство."
        case .cloneUnsupported:
            return "Это приложение нельзя клонировать"
        case .clonesDisabled:
            return "Клоны сейчас недоступны."
        case .validationFailed:
            let lines = fieldMessages(error)
            return lines.isEmpty ? "Проверьте название и значок." : lines.joined(separator: " ")
        case .unauthenticated, .sessionExpired, .devicePendingApple, .deviceNotEligible, .quotaExhausted,
             .noEligibleTeam, .incompatibleDevice, .artifactNotInstallable, .installTokenExpired,
             .offline, .networkError:
            return InstallationCoordinator.message(for: error)
        default:
            return fallback
        }
    }

    /// The server's messages for the fields it rejected, name first.
    static func fieldMessages(_ error: APIError) -> [String] {
        ["display_name", "icon", "reset_icon"].flatMap { error.fields[$0] ?? [] }
            + error.fields.filter { !["display_name", "icon", "reset_icon"].contains($0.key) }
                .sorted { $0.key < $1.key }
                .flatMap(\.value)
    }

    /// The clones section hides itself for these: there is nothing to do on this page.
    static func hidesSection(_ error: APIError) -> Bool {
        error.code == .clonesDisabled
    }

    /// The section says so instead of offering «Создать клон».
    static func blocksCreating(_ error: APIError) -> Bool {
        error.code == .cloneUnsupported || error.code == .appNotInstalled
    }
}
