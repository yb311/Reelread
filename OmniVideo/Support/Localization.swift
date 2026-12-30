import Foundation

enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case auto, zh, en, es
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: L("跟随系统")
        case .zh: "简体中文"
        case .en: "English"
        case .es: "Español"
        }
    }

    var resolved: AppLanguage {
        guard self == .auto else { return self }
        for code in Locale.preferredLanguages {
            if code.hasPrefix("zh") { return .zh }
            if code.hasPrefix("en") { return .en }
            if code.hasPrefix("es") { return .es }
        }
        return .en
    }
}

enum Localizer {
    /// Written on the main thread when the setting changes; reads from other threads only
    /// produce error messages, where a stale language is harmless.
    nonisolated(unsafe) static var language: AppLanguage = AppLanguage.auto.resolved
}

/// Interface text. The Chinese original is the key; see Translations.swift.
func L(_ key: String, _ arguments: CVarArg...) -> String {
    let format: String = switch Localizer.language {
    case .en: translations[key]?.en ?? key
    case .es: translations[key]?.es ?? key
    default: key
    }
    return arguments.isEmpty ? format : String(format: format, arguments: arguments)
}
