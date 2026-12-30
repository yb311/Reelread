import AppKit

/// Talks to anything that offers OpenAI's older Chat Completions format: most services, and the
/// engine that runs models on this Mac.
struct ChatClient: AIClient {
    struct Endpoint: Sendable {
        /// Up to and including the version, such as "https://api.example.com/v1".
        var base: URL
        var key: String
        /// Where the model goes by another name than the one that was chosen.
        var model: String?
    }

    /// Ollama's own format is the only one in which it can be told how much to take in. Asked in the
    /// common one, it would leave out most of a recording without a word.
    enum Format: Sendable { case common, ollama }

    var limits: AILimits
    var abilities: ServiceAbilities
    /// The engine on this Mac only starts when it is needed.
    var endpoint: @Sendable () async throws -> Endpoint
    var transport: AITransport
    /// Added to every request.
    var extras: @Sendable () -> [String: Any] = { [:] }
    var format = Format.common
    /// What runs on this Mac costs nothing, so it is not counted.
    var isFree = false
    /// Called after every request.
    var finished: @Sendable () async -> Void = {}

    func checkKey() async throws { _ = try await answer("test", content: "Reply with OK.", form: nil, maxOutput: nil) }

    // MARK: Jobs

    /// These services answer directly instead of keeping a job. After a pause or a restart the
    /// request is made again.
    func startJob(model: String, parts: [AIPart], schema: [String: Any]) async throws -> String {
        var content: [[String: Any]] = parts.compactMap { part in
            switch part {
            case .text(let text): ["type": "text", "text": text]
            case .image(let data, _): abilities.seesPictures ? ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + data.base64EncodedString()]] : nil
            case .audio, .video: nil
            }
        }
        let strict = limits.needsBounds ? StrictSchema.bounded(StrictSchema.make(schema)) : StrictSchema.make(schema)
        if abilities.form != .schema {
            content.append(["type": "text", "text": "Return ONLY one JSON object, without any other words, that follows this JSON Schema:\n" + String(decoding: try AITransport.body(strict), as: UTF8.self)])
        }
        // Not every service takes a list of parts when all of it is text.
        let isText = content.allSatisfy { $0["type"] as? String == "text" }
        let message = try AITransport.body(["content": isText ? content.compactMap { $0["text"] as? String }.joined(separator: "\n\n") as Any : content])
        let isList = schema["type"] as? String == "array", format = try AITransport.body(strict)
        return RunningJobs.shared.start {
            let content = (try JSONSerialization.jsonObject(with: message) as? [String: Any])?["content"] ?? ""
            let schema = try JSONSerialization.jsonObject(with: format) as? [String: Any]
            let text = try await answer(model, content: content, form: schema, maxOutput: abilities.maxOutput)
            return isList ? StrictSchema.unwrap(text, ["type": "array"]) : text
        }
    }

    func waitForJob(_ id: String) async throws -> String {
        guard let job = RunningJobs.shared.job(id) else { throw AIError(kind: .server, detail: "interrupted", provider: transport.provider) }
        // Without anyone waiting the answer would be lost, so the request ends too.
        let result = await withTaskCancellationHandler { await job.result } onCancel: { RunningJobs.shared.stop(id) }
        RunningJobs.shared.forget(id)
        return try result.get()
    }

    func cancelJob(_ id: String) async { RunningJobs.shared.stop(id) }
    func owns(_ job: String) -> Bool { RunningJobs.shared.job(job) != nil }

    // MARK: Requests

    func generate(model: String, system: String?, messages: [ChatMessage]) async throws -> String {
        let all = (system.map { [["role": "system", "content": $0]] } ?? []) + messages.map { ["role": $0.fromUser ? "user" : "assistant", "content": $0.text] }
        return try await send(["model": model, "messages": all], maxOutput: abilities.maxOutput)
    }

    private func answer(_ model: String, content: Any, form schema: [String: Any]?, maxOutput: Int?) async throws -> String {
        var body: [String: Any] = ["model": model, "messages": [["role": "user", "content": content]]]
        if let schema {
            switch abilities.form {
            case .schema: body["response_format"] = ["type": "json_schema", "json_schema": ["name": "answer", "strict": true, "schema": schema]]
            case .json: body["response_format"] = ["type": "json_object"]
            case .words: break
            }
        }
        return try await send(body, maxOutput: maxOutput)
    }

    private func send(_ body: [String: Any], maxOutput: Int?) async throws -> String {
        var body = body.merging(extras()) { a, _ in a }
        body["stream"] = false
        if let maxOutput { body["max_tokens"] = maxOutput }
        let endpoint = try await endpoint()
        if let model = endpoint.model { body["model"] = model }
        do {
            let text = try await request(body, endpoint)
            await finished()
            return text
        } catch { await finished(); throw error }
    }

    private func request(_ body: [String: Any], _ endpoint: Endpoint) async throws -> String {
        // A model on this Mac can take many minutes, during which nothing arrives.
        let url = format == .ollama ? endpoint.base.deletingLastPathComponent().appendingPathComponent("api/chat") : endpoint.base.appendingPathComponent("chat/completions")
        var request = URLRequest(url: url, timeoutInterval: 7200)
        request.httpMethod = "POST"
        if !endpoint.key.isEmpty { request.setValue("Bearer \(endpoint.key)", forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try AITransport.body(format == .ollama ? inOllamasWords(body) : body)
        let (data, _) = try await transport.send(request, attempts: 3)
        let answer = try transport.object(data)
        if !isFree, let used = answer["usage"] as? [String: Any] {
            func count(_ name: String) -> Int { (used[name] as? NSNumber)?.intValue ?? 0 }
            Meter.add(Usage(provider: transport.provider, model: body["model"] as? String ?? "", input: count("prompt_tokens"), output: count("completion_tokens")))
        }
        let message = format == .ollama ? answer["message"] : (answer["choices"] as? [[String: Any]])?.first?["message"]
        var text = (message as? [String: Any])?["content"] as? String ?? ""
        // Some models think aloud first.
        if let end = text.range(of: "</think>") { text = String(text[end.upperBound...]) }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AIError(kind: .blocked, provider: transport.provider) }
        return text
    }

    private func inOllamasWords(_ body: [String: Any]) -> [String: Any] {
        var options: [String: Any] = [:]
        // What Ollama runs on the internet always takes in as much as it can.
        if abilities.isRemote != true { options["num_ctx"] = abilities.context ?? ServiceAbilities.localContext }
        if let most = body["max_tokens"] { options["num_predict"] = most }
        // Ollama puts the pictures where the text says "[img]". All of it has to be one message:
        // split into many, small models take it for a conversation and lose the thread.
        let messages = (body["messages"] as? [[String: Any]] ?? []).map { message -> [String: Any] in
            var message = message, images: [String] = []
            func plain(_ text: String) -> String { text.replacingOccurrences(of: "[img", with: "(img") }
            if let parts = message["content"] as? [[String: Any]] {
                message["content"] = parts.compactMap { part -> String? in
                    if let text = part["text"] as? String { return plain(text) }
                    guard let image = ((part["image_url"] as? [String: Any])?["url"] as? String)?.components(separatedBy: "base64,").last else { return nil }
                    images.append(image)
                    return "[img]"
                }.joined(separator: "\n\n")
                if !images.isEmpty { message["images"] = images }
            }
            return message
        }
        // A long conversation may lose its beginning, what the system says always stays. Anything else
        // rather fails than being answered without the instructions it starts with.
        let isConversation = messages.first?["role"] as? String == "system"
        var new: [String: Any] = ["model": body["model"] ?? "", "messages": messages, "stream": false, "truncate": isConversation, "options": options]
        if let form = body["response_format"] as? [String: Any] { new["format"] = (form["json_schema"] as? [String: Any])?["schema"] ?? "json" }
        if abilities.thinks == true { new["think"] = false }
        return new
    }

    // MARK: Finding out what a service can do

    /// Tries things out with a few very small requests. Throws if it does not answer at all.
    static func probe(_ endpoint: Endpoint, model: String, transport: AITransport) async throws -> ServiceAbilities {
        func client(_ abilities: ServiceAbilities) -> ChatClient {
            ChatClient(limits: .custom, abilities: abilities, endpoint: { endpoint }, transport: transport)
        }
        var found = ServiceAbilities(form: .words, seesPictures: false)
        _ = try await client(found).answer(model, content: "Reply with OK.", form: nil, maxOutput: nil)
        for limit in [32768, 16384, 8192] where found.maxOutput == nil {
            if (try? await client(found).answer(model, content: "Reply with OK.", form: nil, maxOutput: limit)) != nil { found.maxOutput = limit }
        }
        let schema: [String: Any] = ["type": "object", "properties": ["number": ["type": "integer"]], "required": ["number"]]
        for form in ServiceAbilities.Form.allCases {
            let tried = ServiceAbilities(form: form, seesPictures: false, maxOutput: found.maxOutput)
            let job = try? await client(tried).runJob(model: model, parts: [.text("How many days does a week have? Answer in the field `number`, as JSON.")], schema: schema)
            if let job, ((ModelOutput.json(job) as? [String: Any])?["number"] as? NSNumber)?.intValue == 7 { found.form = form; break }
        }
        let number = String(Int.random(in: 1000...9999))
        if let picture = picture(of: number) {
            let content: [[String: Any]] = [["type": "text", "text": "Which number does the picture show? Reply with the number alone. If you see no picture, reply NONE."],
                                            ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + picture.base64EncodedString()]]]
            found.seesPictures = (try? await client(found).answer(model, content: content, form: nil, maxOutput: nil))?.contains(number) == true
        }
        return found
    }

    static func picture(of text: String) -> Data? {
        guard let context = CGContext(data: nil, width: 640, height: 320, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 320))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 150, weight: .bold), .foregroundColor: NSColor.black]))
        context.textPosition = CGPoint(x: 120, y: 105)
        CTLineDraw(line, context)
        return context.makeImage().flatMap { MediaTools.jpeg($0, quality: 0.8) }
    }
}

/// Requests that take long, for services that do not keep them.
final class RunningJobs: @unchecked Sendable {
    static let shared = RunningJobs()
    private let lock = NSLock()
    private var jobs: [String: Task<String, Error>] = [:]

    func start(_ work: @escaping @Sendable () async throws -> String) -> String {
        let id = "direct:" + UUID().uuidString
        let meter = Meter.current
        lock.withLock { jobs[id] = Task.detached { try await Meter.$current.withValue(meter) { try await work() } } }
        return id
    }

    func job(_ id: String) -> Task<String, Error>? { lock.withLock { jobs[id] } }
    func forget(_ id: String) { lock.withLock { jobs[id] = nil } }
    func stop(_ id: String) { lock.withLock { jobs.removeValue(forKey: id) }?.cancel() }
}
