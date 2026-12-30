import Foundation

/// The work that is handed to an AI. Each can go to a different one.
enum Job: String, CaseIterable, Identifiable, Codable, Sendable {
    /// Also picks the stills, draws diagrams and rewrites.
    case notes
    case questions, translation, subtitles
    var id: String { rawValue }
}

/// Who does a job, and with which model.
struct ModelChoice: Codable, Hashable, Sendable {
    /// One of the names below, or the id of a `Service`.
    var source: String
    /// Empty for this Mac, where the model follows from the memory.
    var model = ""

    static let gemini = "gemini", openAI = "openAI", mac = "mac"
    static let here = ModelChoice(source: mac)
    static func gemini(_ model: GeminiModel) -> ModelChoice { .init(source: gemini, model: model.rawValue) }
    static func openAI(_ model: OpenAIModel) -> ModelChoice { .init(source: openAI, model: model.rawValue) }
    static let openAISpeech = ModelChoice(source: openAI, model: "gpt-transcribe")

    /// What a source is best started with.
    static func usual(_ source: String, for job: Job) -> ModelChoice {
        switch (source, job) {
        case (gemini, .questions): .gemini(.flashLite)
        case (gemini, _): .gemini(.hydrogen)
        case (openAI, .questions): .openAI(.terra)
        case (openAI, .subtitles): .openAISpeech
        case (openAI, _): .openAI(.astra)
        default: ModelChoice(source: source)
        }
    }
}

/// A program on this Mac or a server that runs models, reached through its web interface.
struct Service: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case ollama, lmStudio, llama
        /// Speaks OpenAI's format, and nothing more is known.
        case other
    }

    var id = UUID().uuidString
    var name: String
    /// Up to and including the version, such as "http://localhost:1234/v1".
    var address: String
    var kind = Kind.other
    var hasKey = false
    /// Entered by hand, for services that do not say which models they have.
    var models: [String] = []

    /// Programs people commonly run models with, at the address they use unless told otherwise.
    static let known: [Service] = [
        Service(id: "ollama", name: "Ollama", address: "http://localhost:11434/v1", kind: .ollama),
        Service(id: "lmStudio", name: "LM Studio", address: "http://localhost:1234/v1", kind: .lmStudio),
        Service(id: "jan", name: "Jan", address: "http://localhost:1337/v1"),
        Service(id: "llama", name: "llama.cpp", address: "http://localhost:9931/v1", kind: .llama),
        Service(id: "port8080", name: "LocalAI", address: "http://localhost:8080/v1"),
        Service(id: "port8000", name: "oMLX / vLLM", address: "http://localhost:8000/v1"),
        Service(id: "gpt4all", name: "GPT4All", address: "http://localhost:4891/v1"),
        Service(id: "koboldcpp", name: "KoboldCpp", address: "http://localhost:5001/v1"),
    ]

    var url: URL? {
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme), url.host() != nil else { return nil }
        return url
    }
    /// Without the version.
    var root: URL? { url.map { ["v1", "v2", "v3", "v4", "openai"].contains($0.lastPathComponent) ? $0.deletingLastPathComponent() : $0 } }

    /// Runs here or in the same network, so nothing goes out to the internet.
    var isLocal: Bool {
        guard let host = url?.host()?.lowercased() else { return false }
        if host == "localhost" || host.hasSuffix(".local") || ["::1", "[::1]"].contains(host) { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 127 || parts[0] == 10 || (parts[0], parts[1]) == (192, 168) || parts[0] == 172 && (16...31).contains(parts[1])
    }

    /// Accepts what people copy from a documentation page.
    static func tidied(_ address: String) -> String {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, !text.contains("://") {
            let guess = Service(name: "", address: "http://" + text)
            text = (guess.isLocal ? "http://" : "https://") + text
        }
        for ending in ["/", "/chat/completions", "/models", "/"] { while text.hasSuffix(ending), text.count > ending.count { text.removeLast(ending.count) } }
        // Local programs are known by their port alone; all of them answer below /v1.
        if let url = URL(string: text), url.path.isEmpty, Service(name: "", address: text).isLocal { text += "/v1" }
        return text
    }

    /// Without the publisher: "google/gemma-4-26b" is "gemma-4-26b".
    static func short(_ model: String) -> String { model.split(separator: "/").last.map(String.init) ?? model }
}

/// What a model turned out to be able to do.
struct ServiceAbilities: Codable, Hashable, Sendable {
    /// How it can be made to answer in a fixed form, best first.
    enum Form: String, Codable, CaseIterable, Sendable { case schema, json, words }
    var form = Form.schema
    var seesPictures = true
    /// The longest answer it lets us ask for. Nil if it does not want to be told.
    var maxOutput: Int?
    /// How much it takes in at once, in tokens. Nil if that is not known.
    var context: Int?
    /// Thinks before it answers unless it is told not to.
    var thinks: Bool?
    var hears: Bool?
    var writes: Bool?
    /// Offered by a program on this Mac, but run by its maker on the internet.
    var isRemote: Bool?

    /// More would only cost memory: this is what one part of a recording needs.
    static let localContext = 32_768

    static func local(context: Int?, seesPictures: Bool) -> ServiceAbilities {
        let context = context.map { min($0, localContext) }
        return ServiceAbilities(seesPictures: seesPictures, maxOutput: min(12_000, (context ?? localContext) * 3 / 8), context: context)
    }
}

struct ServiceModel: Hashable, Identifiable, Sendable {
    var id: String
    /// Nil if the service did not say, so it has to be tried out.
    var abilities: ServiceAbilities?

    func can(_ job: Job) -> Bool { job == .subtitles ? abilities?.hears == true : abilities?.writes != false }
}

/// Asks a service who it is and which models it has. Costs nothing.
struct ServiceDirectory: Sendable {
    struct Found: Sendable, Equatable {
        var service: Service
        var models: [ServiceModel]
    }

    var key = ""
    var transport: AITransport

    func look(at service: Service) async throws -> Found {
        guard let base = service.url, let root = service.root else { throw AIError(kind: .network, provider: service.name) }
        func found(_ kind: Service.Kind, _ models: [ServiceModel]) -> Found {
            var service = service
            service.kind = kind
            return Found(service: service, models: models)
        }
        // Whatever is at a local address is first asked in the languages that say more.
        if service.kind == .ollama || service.kind == .other && service.isLocal {
            do { return found(.ollama, try await ollama(root)) } catch { if service.kind == .ollama { throw error } }
        }
        if service.kind == .lmStudio || service.kind == .other && service.isLocal {
            do { return found(.lmStudio, try await lmStudio(root)) } catch let error as AIError {
                // Versions before 0.4 only have the common format.
                if error.kind == .invalidKey || service.kind == .lmStudio && error.kind == .network { throw error }
            }
        }
        guard let list = try await get(base.appendingPathComponent("models"))["data"] as? [[String: Any]] else { throw AIError(kind: .badOutput, provider: service.name) }
        if list.contains(where: { $0["owned_by"] as? String == "llamacpp" }) {
            var found = found(.llama, [])
            if service.id == "port8080" { found.service.name = "llama.cpp" }
            for entry in list { if let id = entry["id"] as? String { found.models.append(await llama(id, entry, root, isOnly: list.count == 1)) } }
            return found
        }
        let others = ["embed", "rerank", "whisper", "tts", "moderation", "dall-e", "transcribe"]
        return found(.other, list.compactMap { $0["id"] as? String }.filter { id in !others.contains { id.localizedCaseInsensitiveContains($0) } }.map { ServiceModel(id: $0) })
    }

    private func get(_ url: URL, json: [String: Any]? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: url, timeoutInterval: 6)
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        if let json {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try AITransport.body(json)
        }
        return try transport.object(await transport.send(request, attempts: 1).0)
    }

    private func ollama(_ root: URL) async throws -> [ServiceModel] {
        guard let list = try await get(root.appendingPathComponent("api/tags"))["models"] as? [[String: Any]] else { throw AIError(kind: .badOutput, provider: transport.provider) }
        var models: [ServiceModel] = []
        for entry in list {
            guard let name = entry["model"] as? String ?? entry["name"] as? String else { continue }
            guard let more = try? await get(root.appendingPathComponent("api/show"), json: ["model": name]) else { continue }
            let skills = more["capabilities"] as? [String] ?? ["completion"], info = more["model_info"] as? [String: Any] ?? [:]
            guard skills.contains("completion") || skills.contains("audio") else { continue }
            let context = (info.first { $0.key.hasSuffix(".context_length") }?.value as? NSNumber)?.intValue
            var abilities = ServiceAbilities.local(context: context, seesPictures: skills.contains("vision"))
            if entry["remote_host"] as? String != nil {
                abilities.isRemote = true
                (abilities.context, abilities.maxOutput) = (context, nil)
            }
            abilities.thinks = skills.contains("thinking")
            abilities.hears = skills.contains("audio")
            abilities.writes = skills.contains("completion")
            models.append(ServiceModel(id: name, abilities: abilities))
        }
        return models
    }

    private func lmStudio(_ root: URL) async throws -> [ServiceModel] {
        guard let list = try await get(root.appendingPathComponent("api/v1/models"))["models"] as? [[String: Any]] else { throw AIError(kind: .badOutput, provider: transport.provider) }
        return list.filter { $0["type"] as? String == "llm" }.compactMap { entry in
            guard let key = entry["key"] as? String else { return nil }
            let skills = entry["capabilities"] as? [String: Any]
            var abilities = ServiceAbilities.local(context: entry["max_context_length"] as? Int, seesPictures: skills?["vision"] as? Bool ?? false)
            abilities.thinks = ((skills?["reasoning"] as? [String: Any])?["allowed_options"] as? [String])?.contains("off")
            return ServiceModel(id: key, abilities: abilities)
        }
    }

    private func llama(_ id: String, _ entry: [String: Any], _ root: URL, isOnly: Bool) async -> ServiceModel {
        var url = root.appendingPathComponent("props")
        if !isOnly { url.append(queryItems: [URLQueryItem(name: "model", value: id)]) }
        let props = try? await get(url), reads = (entry["architecture"] as? [String: Any])?["input_modalities"] as? [String]
        let sees = reads?.contains("image") ?? ((props?["modalities"] as? [String: Any])?["vision"] as? Bool ?? false)
        let context = (props?["default_generation_settings"] as? [String: Any])?["n_ctx"] as? Int
        var abilities = ServiceAbilities.local(context: context.flatMap { $0 > 0 ? $0 : nil }, seesPictures: sees)
        abilities.thinks = true
        return ServiceModel(id: id, abilities: abilities)
    }
}

/// LM Studio loads a model with whatever length its settings say, often far too short for a
/// recording. So the model is loaded with enough room, and let go when it is no longer needed.
actor LMStudioLoader {
    static let shared = LMStudioLoader()

    private struct Loaded { var id: String; var root: URL; var key: String; var users = 0; var idle: Task<Void, Never>? }
    private var loaded: [String: Loaded] = [:]
    private var loading: [String: Task<String, Error>] = [:]
    static let patience = 300.0

    /// The name under which the model answers.
    func start(_ model: String, context: Int, at root: URL, key: String, transport: AITransport) async throws -> String {
        let name = root.absoluteString + "\n" + model
        if let task = loading[name] { _ = try await task.value } else {
            let task = Task { try await find(name, model, context, root, key, transport) }
            loading[name] = task
            defer { loading[name] = nil }
            _ = try await task.value
        }
        guard loaded[name] != nil else { return model }
        loaded[name]!.idle?.cancel()
        loaded[name]!.users += 1
        return loaded[name]!.id
    }

    private func find(_ name: String, _ model: String, _ context: Int, _ root: URL, _ key: String, _ transport: AITransport) async throws -> String {
        func send(_ path: String, _ json: [String: Any]?) async throws -> [String: Any] {
            try transport.object(await transport.send(Self.request(root, path, json, key), attempts: 1).0)
        }
        let list = try await send("api/v1/models", nil)["models"] as? [[String: Any]] ?? []
        let instances = list.first { $0["key"] as? String == model }?["loaded_instances"] as? [[String: Any]] ?? []
        let ids = instances.compactMap { $0["id"] as? String }
        if let mine = loaded[name]?.id, ids.contains(mine) { return mine }
        loaded[name] = nil
        if let ready = instances.first(where: { (($0["config"] as? [String: Any])?["context_length"] as? Int ?? 0) >= context })?["id"] as? String { return ready }
        let id = try await send("api/v1/models/load", ["model": model, "context_length": context])["instance_id"] as? String ?? model
        loaded[name] = Loaded(id: id, root: root, key: key)
        return id
    }

    func finished(_ model: String, at root: URL, transport: AITransport) {
        let name = root.absoluteString + "\n" + model
        guard loaded[name] != nil else { return }
        loaded[name]!.users = max(0, loaded[name]!.users - 1)
        guard loaded[name]!.users == 0 else { return }
        loaded[name]!.idle?.cancel()
        loaded[name]!.idle = Task {
            try? await Task.sleep(for: .seconds(Self.patience))
            if !Task.isCancelled { await unload(name, transport) }
        }
    }

    private func unload(_ name: String, _ transport: AITransport) async {
        guard let model = loaded[name], model.users == 0 else { return }
        loaded[name] = nil
        if let request = try? Self.request(model.root, "api/v1/models/unload", ["instance_id": model.id], model.key) { _ = try? await transport.send(request, attempts: 1) }
    }

    /// Only what was loaded from here. What the reader loaded stays.
    func unloadAll(_ transport: AITransport = AITransport(provider: "LM Studio")) async {
        for name in loaded.keys {
            loaded[name]?.users = 0
            await unload(name, transport)
        }
    }

    private static func request(_ root: URL, _ path: String, _ json: [String: Any]?, _ key: String) throws -> URLRequest {
        // Loading reads many gigabytes from the disk.
        var request = URLRequest(url: root.appendingPathComponent(path), timeoutInterval: json == nil ? 15 : 900)
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        if let json {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try AITransport.body(json)
        }
        return request
    }
}

/// Turns speech into text elsewhere, a phrase at a time. These services say what was spoken but not
/// when, so the sound is cut at pauses on this Mac and the cuts give the time.
struct SpeechClient: Sendable {
    var model: String
    var base: URL
    var key: String
    var transport: AITransport
    /// OpenAI takes several languages as a hint.
    var takesHints = false
    /// A program on this Mac works through them one by one anyway.
    var atOnce = 6

    func text(_ samples: ArraySlice<Float>, languages: [String]) async throws -> (text: String, languages: [String]) {
        let boundary = "reelread-" + UUID().uuidString
        var body = Data()
        func field(_ name: String, _ value: String) { body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)) }
        field("model", model)
        field("response_format", "json")
        if takesHints { for language in languages { field("languages[]", language) } }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(MediaTools.wav(samples))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var request = URLRequest(url: base.appendingPathComponent("audio/transcriptions"), timeoutInterval: 900)
        request.httpMethod = "POST"
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let answer = try transport.object(await transport.send(request, attempts: 5).0)
        guard let text = answer["text"] as? String else { throw AIError(kind: .badOutput, provider: transport.provider) }
        if !transport.isLocal { Meter.add(Usage(provider: transport.provider, model: model, seconds: Double(samples.count) / 16_000)) }
        return (text.trimmingCharacters(in: .whitespacesAndNewlines), (answer["languages"] as? [[String: Any]] ?? []).compactMap { $0["code"] as? String })
    }
}
