import Foundation

enum OpenAIModel: String, CaseIterable, Identifiable, Sendable {
    case astra = "gpt-6.3-astra"
    case sol = "gpt-6.2-sol"
    case terra = "gpt-6.1-terra"
    case luna = "gpt-6-luna"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .astra: "GPT-6.3 Astra"
        case .sol: "GPT-6.2 Sol"
        case .terra: "GPT-6.1 Terra"
        case .luna: "GPT-6 Luna"
        }
    }
}

/// Talks to OpenAI's Responses API. Notes run there in the background, so they survive the app
/// being quit.
struct OpenAIClient: AIClient {
    let key: String
    var base = URL(string: "https://api.openai.com")!
    var transport = AITransport(provider: "OpenAI")

    var limits: AILimits { .openAI }
    /// Marks which service a saved job belongs to.
    private static let mark = "openai:"

    private func request(_ path: String, method: String = "GET", json: [String: Any]? = nil, timeout: Double = 120) throws -> URLRequest {
        var request = URLRequest(url: URL(string: path, relativeTo: base)!, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try AITransport.body(json)
        }
        return request
    }

    func checkKey() async throws { _ = try await transport.send(request("/v1/models", timeout: 20), attempts: 2) }

    func owns(_ job: String) -> Bool { job.hasPrefix(Self.mark) }

    private func path(_ job: String) -> String {
        let id = String(job.dropFirst(job.hasPrefix(Self.mark) ? Self.mark.count : 0))
        return "/v1/responses/" + (id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id)
    }

    func startJob(model: String, parts: [AIPart], schema: [String: Any]) async throws -> String {
        let content = parts.compactMap { part -> [String: Any]? in
            switch part {
            case .text(let text): ["type": "input_text", "text": text]
            case .image(let data, let resolution):
                ["type": "input_image", "image_url": "data:image/jpeg;base64," + data.base64EncodedString(), "detail": resolution == .ultraHigh ? "original" : "high"]
            case .audio, .video: nil
            }
        }
        // `store` is what makes it possible to come back for the result. It is deleted right after.
        let body: [String: Any] = [
            "model": model, "background": true, "store": true, "input": [["role": "user", "content": content]],
            "text": ["format": ["type": "json_schema", "name": "answer", "strict": true, "schema": StrictSchema.make(schema)]],
        ]
        let (data, _) = try await transport.send(request("/v1/responses", method: "POST", json: body, timeout: 600), attempts: 5, onlyWhenBusy: true)
        guard let id = try transport.object(data)["id"] as? String else { throw AIError(kind: .badOutput, provider: transport.provider) }
        // What the answer has to look like is needed again to read it.
        return Self.mark + id + (schema["type"] as? String == "array" ? Self.listMark : "")
    }

    private static let listMark = "#list"

    func waitForJob(_ id: String) async throws -> String {
        let isList = id.hasSuffix(Self.listMark), path = path(isList ? String(id.dropLast(Self.listMark.count)) : id)
        while true {
            let job = try transport.object(await transport.send(request(path, timeout: 60), attempts: 6).0)
            let status = job["status"] as? String ?? ""
            if ["in_progress", "queued"].contains(status) {
                try await Task.sleep(for: .seconds(transport.pollInterval))
                continue
            }
            if let delete = try? request(path, method: "DELETE", timeout: 20) {
                Task.detached { _ = try? await transport.send(delete, attempts: 1) }
            }
            meter(job, model: nil)
            if status == "completed" || status == "incomplete" {
                let text = Self.outputText(job)
                guard !text.isEmpty else { throw AIError(kind: .blocked, provider: transport.provider) }
                return isList ? StrictSchema.unwrap(text, ["type": "array"]) : text
            }
            throw AIError(kind: .server, detail: (job["error"] as? [String: Any])?["message"] as? String ?? status, provider: transport.provider)
        }
    }

    func cancelJob(_ id: String) async {
        let path = path(id.hasSuffix(Self.listMark) ? String(id.dropLast(Self.listMark.count)) : id)
        if let cancel = try? request(path + "/cancel", method: "POST", timeout: 15) { _ = try? await transport.send(cancel, attempts: 1) }
        if let delete = try? request(path, method: "DELETE", timeout: 15) { _ = try? await transport.send(delete, attempts: 1) }
    }

    /// The answer names the exact version of a model, such as "gpt-6.2-sol-2026-11-03".
    private func meter(_ answer: [String: Any], model: String?) {
        guard let used = answer["usage"] as? [String: Any] else { return }
        let name = model ?? answer["model"] as? String ?? ""
        Meter.add(Usage(provider: transport.provider, model: OpenAIModel.allCases.first { name.hasPrefix($0.rawValue) }?.rawValue ?? name, input: (used["input_tokens"] as? NSNumber)?.intValue ?? 0,
                        cached: ((used["input_tokens_details"] as? [String: Any])?["cached_tokens"] as? NSNumber)?.intValue ?? 0, output: (used["output_tokens"] as? NSNumber)?.intValue ?? 0))
    }

    static func outputText(_ response: [String: Any]) -> String {
        (response["output"] as? [[String: Any]] ?? [])
            .filter { $0["type"] as? String == "message" }
            .flatMap { $0["content"] as? [[String: Any]] ?? [] }
            .filter { $0["type"] as? String == "output_text" }
            .compactMap { $0["text"] as? String }
            .joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func generate(model: String, system: String?, messages: [ChatMessage]) async throws -> String {
        var body: [String: Any] = [
            "model": model, "store": false,
            "input": messages.map { ["role": $0.fromUser ? "user" : "assistant", "content": $0.text] },
        ]
        if let system { body["instructions"] = system }
        let (data, _) = try await transport.send(request("/v1/responses", method: "POST", json: body, timeout: 600), attempts: 3)
        let answer = try transport.object(data)
        meter(answer, model: model)
        let text = Self.outputText(answer)
        guard !text.isEmpty else { throw AIError(kind: .blocked, provider: transport.provider) }
        return text
    }
}
