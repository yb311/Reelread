import Foundation

/// How much is sent at once. What a model can take in, and still pay attention to, differs a lot.
struct AILimits: Sendable {
    /// Recordings are worked through in parts of about this many seconds.
    var part = 3600.0
    /// Stills shown side by side to choose from, and how many may be chosen for one part.
    var candidates = StillSelector.maxCandidates
    var stills = StillSelector.maxChosen
    /// Characters of text read off the picture.
    var screen = 200_000
    /// Characters of a recording that go along with a question or a drawing.
    var material = 600_000
    var linesTranslatedAtOnce = 60
    var seesPictures = true
    /// Whether what matters is said once more after long material. Smaller models have forgotten the
    /// beginning by then, and answer in the language of the recording.
    var needsReminder = true
    /// Small models do not always know when to stop: given a form that allows it, they go on with
    /// empty sections until they are cut off. Their form sets an end, see `StrictSchema.bounded`.
    var needsBounds = false
    /// The same models write better notes one section at a time.
    var writesSectionBySection: Bool { needsBounds }

    /// They also see things in a picture that are not there. With nobody asking, a wrong mark is worse than none.
    var marksByItself: Bool { seesPictures && !needsBounds }

    static let gemini = AILimits(needsReminder: false)
    /// Requests above 272,000 tokens cost twice as much.
    static let openAI = AILimits(material: 240_000)
    /// Nothing is known about these, so they get what most can take.
    static let custom = AILimits(part: 1800, candidates: 60, stills: 24, screen: 40_000, material: 100_000, linesTranslatedAtOnce: 40)
    static let local = AILimits(part: 720, candidates: 36, stills: 10, screen: 9_000, material: 26_000, linesTranslatedAtOnce: 25)

    /// For a model that takes in less than what `local` is made for. The instructions need the same room.
    static func local(context: Int) -> AILimits {
        let instructions = 6000.0, share = min(1, max(0.1, (Double(context) - instructions) / (Double(ServiceAbilities.localContext) - instructions)))
        func part(_ value: Int, _ least: Int) -> Int { max(least, Int(Double(value) * share)) }
        return AILimits(part: max(120, local.part * share), candidates: part(local.candidates, 8), stills: part(local.stills, 2), screen: part(local.screen, 1000),
                        material: part(local.material, 3000), linesTranslatedAtOnce: part(local.linesTranslatedAtOnce, 6))
    }
}

/// One piece of a request.
enum AIPart: Sendable {
    case text(String)
    /// What an image costs at Gemini: about 1120 tokens in high resolution, 2240 in ultra high.
    enum Resolution: String, Sendable { case high, ultraHigh = "ultra_high" }
    case image(Data, Resolution)
    // Only Gemini hears and watches.
    case audio(GeminiFile)
    case video(GeminiFile, fps: Double?)
}

/// A service or program that answers. Longer work runs as a job that is asked for again and again.
protocol AIClient: Sendable {
    var limits: AILimits { get }
    /// Throws if the service cannot be used with what was entered.
    func checkKey() async throws
    func startJob(model: String, parts: [AIPart], schema: [String: Any]) async throws -> String
    func waitForJob(_ id: String) async throws -> String
    func cancelJob(_ id: String) async
    /// Whether the job was started here and may still be running.
    func owns(_ job: String) -> Bool
    func generate(model: String, system: String?, messages: [ChatMessage]) async throws -> String
}

extension AIClient {
    /// Runs a short job that is simply started again if the app is interrupted.
    func runJob(model: String, parts: [AIPart], schema: [String: Any]) async throws -> String {
        let id = try await startJob(model: model, parts: parts, schema: schema)
        do { return try await waitForJob(id) } catch {
            if Task.isCancelled || error is CancellationError { Task.detached { await cancelJob(id) } }
            throw error
        }
    }
}

/// A client with the model chosen for a job.
struct AI: Sendable {
    var client: any AIClient
    var model: String
    var limits: AILimits { client.limits }

    /// A prompt that ends with long material.
    func reminding(_ prompt: String, _ language: String) -> String {
        limits.needsReminder ? prompt + "\n\n" + Prompts.reminder(language: language) : prompt
    }
}

struct AIError: LocalizedError {
    enum Kind { case invalidKey, quota, network, blocked, server, badOutput }
    var kind: Kind
    var detail = ""
    var provider = "Gemini"
    /// A program on this Mac, which may simply not be open.
    var isLocal = false

    /// Running the same request again may well succeed.
    var isRetryable: Bool { kind == .server || kind == .badOutput || kind == .blocked }

    var errorDescription: String? {
        switch kind {
        case .invalidKey: L("%@ API Key 无效或没有权限，请在设置里检查。", provider)
        case .quota: L("%@ 用量已达上限，请稍后重试，或检查账号的额度。", provider)
        case .network where isLocal: L("连不上 %@，请确认它已经打开，并且服务在运行。", provider)
        case .network: L("连不上 %@，请检查网络后重试。", provider)
        case .blocked: L("%@ 没有返回内容，可能被误判拦截。重试一次，或在设置里换个模型。", provider)
        case .server: L("%@ 处理失败：%@", provider, detail)
        case .badOutput: L("%@ 返回的结果无法读取，请重试。", provider)
        }
    }
}

/// Sends requests and tries again when a service is busy. The same for all of them.
struct AITransport: Sendable {
    var provider: String
    var session: URLSession = .shared
    var pollInterval: Double = 5
    var isLocal = false

    func send(_ request: URLRequest, upload file: URL? = nil, attempts: Int = 4, onlyWhenBusy: Bool = false) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            attempt += 1
            do {
                let (data, response) = if let file { try await session.upload(for: request, fromFile: file) }
                    else { try await session.data(for: request) }
                guard let http = response as? HTTPURLResponse else { throw AIError(kind: .network, provider: provider, isLocal: isLocal) }
                if (200..<300).contains(http.statusCode) { return (data, http) }
                let error = error(status: http.statusCode, data: data)
                guard attempt < attempts, http.statusCode == 429 || (http.statusCode >= 500 && !onlyWhenBusy) else { throw error }
            } catch let error as URLError {
                if error.code == .cancelled { throw CancellationError() }
                guard attempt < attempts, !onlyWhenBusy else { throw AIError(kind: .network, provider: provider, isLocal: isLocal) }
            }
            try await Task.sleep(for: .seconds(min(pollInterval, 2) * pow(2, Double(attempt - 1))))
        }
    }

    func error(status: Int, data: Data) -> AIError {
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let error = body?["error"] as? [String: Any]
        let message = error?["message"] as? String ?? body?["error"] as? String ?? body?["message"] as? String ?? "HTTP \(status)"
        if status == 401 || status == 403 || (status == 400 && message.localizedCaseInsensitiveContains("api key")) {
            return AIError(kind: .invalidKey, provider: provider)
        }
        if status == 429 { return AIError(kind: .quota, provider: provider) }
        return AIError(kind: .server, detail: message, provider: provider)
    }

    func object(_ data: Data) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AIError(kind: .badOutput, provider: provider) }
        return object
    }

    /// Keys are sorted, because models answer in the order of the schema: a section is planned
    /// (`aim`, `basis`) before it is written (`parts`).
    static func body(_ json: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: json, options: .sortedKeys) }
}

/// Some services only accept objects as the whole answer, and want every object closed.
enum StrictSchema {
    private static let wrapper = "list"

    static func make(_ schema: [String: Any]) -> [String: Any] {
        let closed = close(schema)
        guard schema["type"] as? String == "array" else { return closed }
        return ["type": "object", "properties": [wrapper: closed], "required": [wrapper], "additionalProperties": false]
    }

    /// The answer as the schema had asked for it.
    static func unwrap(_ answer: String, _ schema: [String: Any]) -> String {
        guard schema["type"] as? String == "array", let object = ModelOutput.json(answer) as? [String: Any], let list = object[wrapper],
              let data = try? JSONSerialization.data(withJSONObject: list) else { return answer }
        return String(decoding: data, as: UTF8.self)
    }

    private static func close(_ schema: [String: Any]) -> [String: Any] {
        var schema = schema
        if let properties = schema["properties"] as? [String: [String: Any]] {
            schema["properties"] = properties.mapValues(close)
            schema["additionalProperties"] = false
        }
        if let items = schema["items"] as? [String: Any] { schema["items"] = close(items) }
        return schema
    }

    /// The same with an end to every list.
    static func bounded(_ schema: [String: Any]) -> [String: Any] {
        var schema = schema
        if let properties = schema["properties"] as? [String: [String: Any]] { schema["properties"] = properties.mapValues(bounded) }
        if let items = schema["items"] as? [String: Any] {
            schema["items"] = bounded(items)
            if schema["maxItems"] == nil { schema["maxItems"] = 60 }
        }
        return schema
    }
}
