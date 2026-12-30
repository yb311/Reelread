import Observation
import SwiftUI

enum ThemeSetting: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: L("跟随系统")
        case .light: L("浅色")
        case .dark: L("深色")
        }
    }
    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

@MainActor @Observable
final class AppSettings {
    /// Who does what.
    private var choices: [String: ModelChoice] { didSet { store(encoded: choices, "choices") } }
    /// Services that were added, or found on this Mac and used.
    private(set) var services: [Service] { didSet { store(encoded: services, "services") } }
    /// What the models of services can do, as far as it was found out.
    private var abilities: [String: ServiceAbilities] { didSet { store(encoded: abilities, "abilities") } }
    /// The guide shown at the first start has been finished or skipped.
    var isSetUp: Bool { didSet { store(isSetUp, "isSetUp") } }
    var length: SummaryLength { didSet { store(length.rawValue, "length") } }
    var defaultMode: ProcessingMode { didSet { store(defaultMode.rawValue, "defaultMode") } }
    var askOnImport: Bool { didSet { store(askOnImport, "askOnImport") } }
    /// Whether new notes get marks in the stills where something important is hard to find.
    var marksStills: Bool { didSet { store(marksStills, "marksStills") } }
    /// Send the AI the whole video, besides the stills, subtitles and text in the picture.
    var watchesVideos: Bool { didSet { store(watchesVideos, "watchesVideos") } }
    var theme: ThemeSetting { didSet { store(theme.rawValue, "theme") } }
    var language: AppLanguage {
        didSet {
            store(language.rawValue, "language")
            Localizer.language = language.resolved
        }
    }
    /// Language code for notes, or "auto" to follow the interface.
    var noteLanguage: String { didSet { store(noteLanguage, "noteLanguage") } }
    var showCaptions: Bool { didSet { store(showCaptions, "showCaptions") } }
    /// What subtitles show once they are translated.
    var captionContent: Subtitles.Content { didSet { store(captionContent.rawValue, "captionContent") } }
    /// Translate subtitles in another language as part of processing.
    var translatesSubtitles: Bool {
        didSet {
            store(translatesSubtitles, "translatesSubtitles")
            if translatesSubtitles, captionContent == .original { captionContent = .both }
        }
    }
    /// Language code, or "auto" to follow the notes.
    var subtitleLanguage: String { didSet { store(subtitleLanguage, "subtitleLanguage") } }
    var captionSize: Double { didSet { store(captionSize, "captionSize") } }
    private(set) var apiKey: String?
    private(set) var openAIKey: String?
    private var serviceKeys: [String: String] = [:]

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let usesKeychain: Bool

    init(defaults: UserDefaults = .standard, testKey: String? = nil) {
        self.defaults = defaults
        func value<T: RawRepresentable>(_ key: String, _ fallback: T) -> T where T.RawValue == String {
            defaults.string(forKey: key).flatMap(T.init(rawValue:)) ?? fallback
        }
        func decoded<T: Decodable>(_ key: String) -> T? { defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) } }
        let old = EarlierSettings(defaults)
        choices = decoded("choices") ?? old.choices
        services = decoded("services") ?? old.services
        abilities = decoded("abilities") ?? old.abilities
        length = value("length", .medium)
        defaultMode = value("defaultMode", .both)
        askOnImport = defaults.bool(forKey: "askOnImport")
        marksStills = defaults.object(forKey: "marksStills") as? Bool ?? true
        watchesVideos = defaults.bool(forKey: "watchesVideos")
        theme = value("theme", .system)
        language = value("language", .auto)
        noteLanguage = defaults.string(forKey: "noteLanguage") ?? "auto"
        showCaptions = defaults.object(forKey: "showCaptions") as? Bool ?? true
        captionContent = value("captionContent", .original)
        translatesSubtitles = defaults.object(forKey: "translatesSubtitles") as? Bool ?? false
        subtitleLanguage = defaults.string(forKey: "subtitleLanguage") ?? "auto"
        captionSize = defaults.object(forKey: "captionSize") as? Double ?? 18
        usesKeychain = testKey == nil
        let gemini = testKey.map { $0.isEmpty ? nil : $0 } ?? Keychain.readKey(KeyOwner.gemini.account)
        apiKey = gemini
        openAIKey = testKey == nil ? Keychain.readKey(KeyOwner.openAI.account) : nil
        // Whoever has been using the app already needs no guide.
        isSetUp = defaults.object(forKey: "isSetUp") as? Bool ?? (gemini != nil)
        if usesKeychain { for service in services where service.hasKey { serviceKeys[service.id] = Keychain.readKey(KeyOwner.service(service.id).account) } }
        Localizer.language = language.resolved
    }

    private func store(_ value: Any, _ key: String) { defaults.set(value, forKey: key) }

    private func store(encoded value: some Encodable, _ key: String) { if let data = try? JSONEncoder().encode(value) { store(data, key) } }

    // MARK: Who does what

    func choice(_ job: Job) -> ModelChoice { choices[job.rawValue] ?? .usual(ModelChoice.gemini, for: job) }
    func choose(_ choice: ModelChoice, for job: Job) { choices[job.rawValue] = choice }

    /// Only Gemini can watch. The model that writes the notes does, if it is one of them.
    var watchingModel: GeminiModel {
        let notes = choice(.notes)
        return notes.source == ModelChoice.gemini ? GeminiModel(rawValue: notes.model) ?? .hydrogen : .hydrogen
    }

    func service(_ id: String) -> Service? { services.first { $0.id == id } ?? Service.known.first { $0.id == id } }

    func keep(_ service: Service) {
        if let n = services.firstIndex(where: { $0.id == service.id }) { if services[n] != service { services[n] = service } } else { services.append(service) }
    }

    /// Jobs it did go back to Gemini or this Mac, whichever did the rest.
    func remove(_ id: String) {
        _ = setKey(nil, for: .service(id))
        services.removeAll { $0.id == id }
        for name in abilities.keys where name.hasPrefix(id + "\n") { abilities[name] = nil }
        for job in Job.allCases where choice(job).source == id { choose(apiKey == nil ? (openAIKey == nil || job == .subtitles ? .here : .usual(ModelChoice.openAI, for: job)) : .usual(ModelChoice.gemini, for: job), for: job) }
    }

    func abilities(_ choice: ModelChoice) -> ServiceAbilities? { abilities[choice.source + "\n" + choice.model] }
    func setAbilities(_ new: ServiceAbilities?, of choice: ModelChoice) {
        let name = choice.source + "\n" + choice.model
        if abilities[name] != new { abilities[name] = new }
    }

    // MARK: Keys

    enum KeyOwner: Hashable, Sendable {
        case gemini, openAI, service(String)
        /// The name in the keychain. The first service there could be had no name of its own.
        var account: String {
            switch self {
            case .gemini: "gemini-api-key"
            case .openAI: "openai-api-key"
            case .service(let id): id == EarlierSettings.serviceID ? "custom-api-key" : "service-key-" + id
            }
        }
    }

    func key(_ owner: KeyOwner) -> String? {
        switch owner {
        case .gemini: apiKey
        case .openAI: openAIKey
        case .service(let id): serviceKeys[id]
        }
    }

    func setKey(_ key: String?, for owner: KeyOwner = .gemini) -> Bool {
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        let new = trimmed?.isEmpty == false ? trimmed : nil
        // Nothing is asked of the keychain for services that never had a key.
        if case .service(let id) = owner, new == nil, serviceKeys[id] == nil { return true }
        guard !usesKeychain || Keychain.saveKey(new, owner.account) else { return false }
        switch owner {
        case .gemini: apiKey = new
        case .openAI: openAIKey = new
        case .service(let id):
            serviceKeys[id] = new
            if var service = service(id) { service.hasKey = new != nil; keep(service) }
        }
        return true
    }

    /// English name of the language notes are written in, for the prompt.
    var noteLanguageName: String { Self.englishName(noteLanguageCode) }

    private var noteLanguageCode: String {
        noteLanguage == "auto" ? (language == .auto ? Locale.preferredLanguages.first ?? "en" : language.resolved.rawValue) : noteLanguage
    }

    /// Which Chinese characters the reader is used to.
    var prefersTraditional: Bool { noteLanguageName == "Traditional Chinese" }

    var subtitleLanguageCode: String { subtitleLanguage == "auto" ? noteLanguageCode : subtitleLanguage }
    var subtitleLanguageName: String { Self.englishName(subtitleLanguageCode) }

    /// Name in the language of the interface.
    static func name(_ code: String) -> String {
        // Regions only get in the way here: "zh-Hans-CN" is just Chinese.
        let short = code.hasPrefix("zh") ? (englishName(code) == "Traditional Chinese" ? "zh-Hant" : "zh-Hans") : ["pt-PT", "pt-BR"].contains(code) ? code : String(code.prefix { $0 != "-" })
        return Locale(identifier: Localizer.language.rawValue).localizedString(forIdentifier: short)?.localizedCapitalized ?? code
    }

    private static func englishName(_ code: String) -> String {
        if code.hasPrefix("zh") {
            return code.contains("Hant") || code.contains("TW") || code.contains("HK") ? "Traditional Chinese" : "Simplified Chinese"
        }
        return Locale(identifier: "en").localizedString(forIdentifier: code) ?? "English"
    }

    static let noteLanguages: [String] = [
        "af", "sq", "am", "ar", "hy", "as", "az", "eu", "bn", "bs", "bg", "ca", "zh", "zh-Hant", "hr", "cs", "da", "nl", "en", "et",
        "fa", "fil", "fi", "fr", "gl", "ka", "de", "el", "gu", "he", "hi", "hu", "is", "id", "it", "ja", "kn", "kk", "km", "ko", "lo",
        "lv", "lt", "ms", "ml", "mr", "mn", "ne", "no", "or", "pl", "pt-PT", "pt-BR", "pa", "ro", "ru", "sr", "sk", "sl", "es", "sw",
        "sv", "ta", "te", "th", "tr", "uk", "ur", "uz", "vi", "zu",
    ]
}

/// Up to December 2026 one provider did everything but the subtitles.
fileprivate struct EarlierSettings {
    static let serviceID = "custom"
    var choices: [String: ModelChoice] = [:]
    var services: [Service] = []
    var abilities: [String: ServiceAbilities] = [:]

    init(_ defaults: UserDefaults) {
        struct Custom: Decodable { var address: String; var model: String; var abilities: ServiceAbilities }
        func text(_ key: String) -> String? { defaults.string(forKey: key) }
        if let custom = defaults.data(forKey: "customService").flatMap({ try? JSONDecoder().decode(Custom.self, from: $0) }), !custom.model.isEmpty {
            let host = URL(string: custom.address)?.host() ?? custom.address
            services = [Service(id: Self.serviceID, name: host, address: custom.address, hasKey: true, models: [custom.model])]
            abilities[Self.serviceID + "\n" + custom.model] = custom.abilities
            if text("provider") == "custom" { for job in [Job.notes, .questions, .translation] { choices[job.rawValue] = ModelChoice(source: Self.serviceID, model: custom.model) } }
        }
        func set(_ source: String, _ notes: String?, _ questions: String?) {
            for (job, model) in [(Job.notes, notes), (.questions, questions), (.translation, notes)] {
                var choice = ModelChoice.usual(source, for: job)
                if let model { choice.model = model } else if job == .translation { choice.model = ModelChoice.usual(source, for: .notes).model }
                choices[job.rawValue] = choice
            }
        }
        switch text("provider") {
        case "openAI": set(ModelChoice.openAI, text("openAINotesModel"), text("openAIChatModel"))
        case "local": set(ModelChoice.mac, nil, nil)
        case "custom" where !choices.isEmpty: break
        default: set(ModelChoice.gemini, text("notesModel"), text("chatModel"))
        }
        var subtitles = text("subtitleSource") == "local" ? .here : ModelChoice.usual(ModelChoice.gemini, for: .subtitles)
        if subtitles.source == ModelChoice.gemini, let model = text("transcriptModel") { subtitles.model = model }
        choices[Job.subtitles.rawValue] = subtitles
    }
}
