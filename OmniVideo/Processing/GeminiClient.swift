import Foundation

enum GeminiModel: String, CaseIterable, Identifiable, Sendable {
    case hydrogen = "gemini-4-hydrogen"
    case flash = "gemini-3.8-flash"
    case flashLite = "gemini-3.5-flash-lite"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .hydrogen: "Gemini 4 Hydrogen"
        case .flash: "Gemini 3.8 Flash"
        case .flashLite: "Gemini 3.5 Flash-Lite"
        }
    }
}

extension GeminiModel {
    /// US dollars per million input tokens. Only for estimates.
    var inputPrice: Double { Price.of(rawValue)?.input ?? 0 }
}

struct GeminiFile: Sendable {
    var name: String
    var uri: String
    var mimeType: String
}

/// Talks to the Gemini REST API directly; there is no server in between.
struct GeminiClient: AIClient {
    let key: String
    var base = URL(string: "https://generativelanguage.googleapis.com")!
    var transport = AITransport(provider: "Gemini")
    var limits: AILimits { .gemini }
    private var pollInterval: Double { transport.pollInterval }

    private func json(_ part: AIPart) -> [String: Any] {
        switch part {
        case .text(let s): ["type": "text", "text": s]
        case .image(let d, let resolution): ["type": "image", "data": d.base64EncodedString(), "mime_type": "image/jpeg", "resolution": resolution.rawValue]
        case .audio(let f): ["type": "audio", "uri": f.uri, "mime_type": f.mimeType]
        case .video(let f, let fps):
            ["type": "video", "uri": f.uri, "mime_type": f.mimeType, "processing": fps.map { ["type": "static", "fps": $0] as [String: Any] } ?? "agentic" as Any]
        }
    }

    private func request(_ path: String, method: String = "GET", json: [String: Any]? = nil, timeout: Double = 120) throws -> URLRequest {
        var request = URLRequest(url: URL(string: path, relativeTo: base)!, timeoutInterval: timeout)
        request.httpMethod = method
        // Header, never the query string, so the key cannot end up in logs.
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try AITransport.body(json)
        }
        return request
    }

    private func send(_ request: URLRequest, upload file: URL? = nil, attempts: Int = 4, onlyWhenBusy: Bool = false) async throws -> (Data, HTTPURLResponse) {
        try await transport.send(request, upload: file, attempts: attempts, onlyWhenBusy: onlyWhenBusy)
    }

    private func object(_ data: Data) throws -> [String: Any] { try transport.object(data) }

    /// Jobs of other services carry a mark.
    func owns(_ job: String) -> Bool { !job.contains(":") }

    /// Throws if the key does not work.
    func checkKey() async throws {
        _ = try await send(request("/v1beta/models?pageSize=1", timeout: 20), attempts: 2)
    }

    // MARK: Files

    func upload(_ file: URL, mimeType: String) async throws -> GeminiFile {
        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int ?? 0
        // The file name can be private, so only a generic one is sent.
        var start = try request("/upload/v1beta/files", method: "POST", json: ["file": ["display_name": "media"]])
        start.setValue("resumable", forHTTPHeaderField: "X-Goog-Upload-Protocol")
        start.setValue("start", forHTTPHeaderField: "X-Goog-Upload-Command")
        start.setValue(String(size), forHTTPHeaderField: "X-Goog-Upload-Header-Content-Length")
        start.setValue(mimeType, forHTTPHeaderField: "X-Goog-Upload-Header-Content-Type")
        let (_, response) = try await send(start)
        guard let target = response.value(forHTTPHeaderField: "x-goog-upload-url").flatMap(URL.init(string:)) else {
            throw AIError(kind: .server, detail: "upload")
        }
        var put = URLRequest(url: target, timeoutInterval: 3600)
        put.httpMethod = "POST"
        put.setValue("0", forHTTPHeaderField: "X-Goog-Upload-Offset")
        put.setValue("upload, finalize", forHTTPHeaderField: "X-Goog-Upload-Command")
        let (data, _) = try await send(put, upload: file, attempts: 1)
        var info = try object(data)["file"] as? [String: Any] ?? [:]
        guard let name = info["name"] as? String else { throw AIError(kind: .badOutput) }
        let deadline = Date().addingTimeInterval(1800)
        while info["state"] as? String == "PROCESSING" {
            guard Date() < deadline else { throw AIError(kind: .server, detail: "timeout") }
            try await Task.sleep(for: .seconds(min(pollInterval, 2)))
            info = try object(await send(request("/v1beta/\(name)")).0)
        }
        guard info["state"] as? String != "FAILED", let uri = info["uri"] as? String else {
            throw AIError(kind: .server, detail: "file")
        }
        return GeminiFile(name: name, uri: uri, mimeType: mimeType)
    }

    func deleteFile(_ name: String) async {
        guard let request = try? request("/v1beta/\(name)", method: "DELETE", timeout: 20) else { return }
        _ = try? await send(request, attempts: 1)
    }

    // MARK: Background jobs

    /// Starts a job that keeps running at Gemini, so it survives the app being quit.
    func startJob(model: String, parts: [AIPart], schema: [String: Any]) async throws -> String {
        let body: [String: Any] = [
            "model": model, "background": true, "store": true, "stream": false,
            "input": parts.map(json),
            "generation_config": ["max_output_tokens": 65536],
            "response_format": ["type": "text", "mime_type": "application/json", "schema": schema],
        ]
        // Only retried when turned away: after a dropped connection the job may be running already.
        let (data, _) = try await send(request("/v1beta/interactions", method: "POST", json: body, timeout: 300), attempts: 5, onlyWhenBusy: true)
        guard let id = try object(data)["id"] as? String else { throw AIError(kind: .badOutput) }
        return id
    }

    func waitForJob(_ id: String) async throws -> String {
        let path = "/v1beta/interactions/\(id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id)"
        while true {
            let job = try object(await send(request(path, timeout: 60), attempts: 6).0)
            let status = job["status"] as? String ?? ""
            if ["in_progress", "queued", "idle"].contains(status) {
                try await Task.sleep(for: .seconds(pollInterval))
                continue
            }
            if let delete = try? request(path, method: "DELETE", timeout: 20) {
                Task.detached { _ = try? await send(delete, attempts: 1) }
            }
            if let used = job["usage"] as? [String: Any] {
                func count(_ name: String) -> Int { (used[name] as? NSNumber)?.intValue ?? 0 }
                Meter.add(Usage(provider: transport.provider, model: job["model"] as? String ?? "", input: count("total_input_tokens") + count("total_tool_use_tokens"),
                                cached: count("total_cached_tokens"), output: count("total_output_tokens") + count("total_thought_tokens")))
            }
            let text = Self.outputText(job)
            // `incomplete` means the output limit was reached; what was produced is still usable.
            if status == "completed" || status == "incomplete" {
                guard !text.isEmpty else { throw AIError(kind: .blocked) }
                return text
            }
            let errors = (job["errors"] as? [[String: Any]] ?? []).compactMap { $0["message"] as? String }
            throw AIError(kind: .server, detail: errors.first ?? status)
        }
    }

    func cancelJob(_ id: String) async {
        guard let request = try? request("/v1beta/interactions/\(id)/cancel", method: "POST", timeout: 15) else { return }
        _ = try? await send(request, attempts: 1)
    }

    static func outputText(_ job: [String: Any]) -> String {
        if let text = job["output_text"] as? String { return text }
        return (job["steps"] as? [[String: Any]] ?? [])
            .filter { ($0["type"] as? String ?? "model_output") == "model_output" }
            .flatMap { $0["content"] as? [[String: Any]] ?? [] }
            .filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Chat

    func generate(model: String, system: String?, messages: [ChatMessage]) async throws -> String {
        var body: [String: Any] = [
            "contents": messages.map { ["role": $0.fromUser ? "user" : "model", "parts": [["text": $0.text]]] },
        ]
        if let system { body["systemInstruction"] = ["parts": [["text": system]]] }
        let (data, _) = try await send(request("/v1beta/models/\(model):generateContent", method: "POST", json: body, timeout: 300), attempts: 3)
        let answer = try object(data), candidates = answer["candidates"] as? [[String: Any]]
        if let used = answer["usageMetadata"] as? [String: Any] {
            func count(_ name: String) -> Int { (used[name] as? NSNumber)?.intValue ?? 0 }
            Meter.add(Usage(provider: transport.provider, model: model, input: count("promptTokenCount"), cached: count("cachedContentTokenCount"), output: count("candidatesTokenCount") + count("thoughtsTokenCount")))
        }
        let parts = (candidates?.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
        let text = parts.filter { $0["thought"] as? Bool != true }.compactMap { $0["text"] as? String }.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AIError(kind: .blocked) }
        return text
    }
}
