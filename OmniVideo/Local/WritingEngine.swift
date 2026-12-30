import AppKit

/// Runs a language model on this Mac with the llama-server that comes inside the app, see
/// Scripts/build-engines.sh. It listens to this Mac alone, asks for a password made up each time,
/// and quits when it has not been needed for a while, because the model takes up a lot of memory.
actor WritingEngine {
    static let shared = WritingEngine()

    private var process: Process?
    /// The program quits when this is closed, also when the app crashes.
    private var lifeline: Pipe?
    private var endpoint: ChatClient.Endpoint?
    private var starting: Task<ChatClient.Endpoint, Error>?
    private var running: LocalModel?
    private var idle: Task<Void, Never>?

    /// Room for the instructions, what one part of a recording says and shows, and the answer.
    static let context = 32_768
    private static let patience = 300.0

    func start(_ model: LocalModel, in folder: URL) async throws -> ChatClient.Endpoint {
        idle?.cancel()
        defer { rest() }
        if let endpoint, running == model, process?.isRunning == true { return endpoint }
        if let starting { return try await starting.value }
        stop()
        let task = Task { try await launch(model, in: folder) }
        starting = task
        defer { starting = nil }
        do {
            let found = try await task.value
            (endpoint, running) = (found, model)
            return found
        } catch { stop(); throw error }
    }

    /// Frees the memory after a while. Requests that are still being answered are left to finish.
    private func rest() {
        idle?.cancel()
        idle = Task {
            while true {
                try? await Task.sleep(for: .seconds(Self.patience))
                if Task.isCancelled { return }
                if await !isAnswering() { return stop() }
            }
        }
    }

    private func isAnswering() async -> Bool {
        guard let endpoint, let slots = try? await get("slots", endpoint), let list = try? JSONSerialization.jsonObject(with: slots) as? [[String: Any]] else { return false }
        return list.contains { $0["is_processing"] as? Bool == true }
    }

    func stop() {
        try? lifeline?.fileHandleForWriting.close()
        process?.terminate()
        (process, lifeline, endpoint, running) = (nil, nil, nil, nil)
    }

    private func get(_ path: String, _ endpoint: ChatClient.Endpoint) async throws -> Data {
        var request = URLRequest(url: endpoint.base.deletingLastPathComponent().appendingPathComponent(path), timeoutInterval: 10)
        request.setValue("Bearer \(endpoint.key)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    private func launch(_ model: LocalModel, in folder: URL) async throws -> ChatClient.Endpoint {
        guard let tool = Bundle.main.url(forAuxiliaryExecutable: "llama-server"), let port = Self.freePort() else { throw ModelError.didNotStart("llama-server") }
        let names = model.files.map(\.name)
        guard let weights = names.first(where: { !$0.contains("mmproj") }), let eyes = names.first(where: { $0.contains("mmproj") }) else { throw ModelError.didNotStart(model.title) }
        let key = UUID().uuidString, log = FileManager.default.temporaryDirectory.appendingPathComponent("reelread-engine.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let process = Process(), lifeline = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // A program is not told when the one that started it is gone, but its input ends.
        process.arguments = ["-c", #"exec 3<&0; "$@" </dev/null & p=$!; (cat <&3 >/dev/null; kill $p 2>/dev/null) & trap 'kill $p' TERM; wait $p"#, "sh", tool.path,
                             "-m", folder.appendingPathComponent(weights).path, "--mmproj", folder.appendingPathComponent(eyes).path,
                             "--host", "127.0.0.1", "--port", String(port), "-c", String(Self.context), "-np", "1", "-ngl", "999",
                             "--jinja", "--no-ui", "--offline", "--cache-ram", "0", "--slots"]
        // Not as an argument, which other programs could read.
        process.environment = ProcessInfo.processInfo.environment.merging(["LLAMA_API_KEY": key]) { $1 }
        process.standardInput = lifeline
        let output = try FileHandle(forWritingTo: log)
        process.standardOutput = output
        process.standardError = output
        try process.run()
        (self.process, self.lifeline) = (process, lifeline)
        let endpoint = ChatClient.Endpoint(base: URL(string: "http://127.0.0.1:\(port)/v1")!, key: key)
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline, process.isRunning {
            try Task.checkCancellation()
            if (try? await get("health", endpoint)) != nil { return endpoint }
            try await Task.sleep(for: .milliseconds(300))
        }
        let detail = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").last { $0.localizedCaseInsensitiveContains("error") || $0.contains("failed") }
        throw ModelError.didNotStart(detail.map { String($0.prefix(200)) } ?? model.title)
    }

    private static func freePort() -> Int? {
        let socket = socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { return nil }
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        return withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { raw in
                bind(socket, raw, size) == 0 && getsockname(socket, raw, &size) == 0
            }
        } ? Int(UInt16(bigEndian: address.sin_port)) : nil
    }
}

extension ChatClient {
    static func onThisMac(_ model: LocalModel, in folder: URL) -> ChatClient {
        // Thinking first makes this size of model several times slower.
        var limits = AILimits.local
        limits.needsBounds = true
        return ChatClient(limits: limits, abilities: ServiceAbilities(form: .schema, seesPictures: true, maxOutput: 12_000),
                   endpoint: { try await WritingEngine.shared.start(model, in: folder) }, transport: AITransport(provider: L("本地模型")),
                   // Chosen more freely, words of other languages slip into the text now and then.
                   extras: { ["chat_template_kwargs": ["enable_thinking": false], "cache_prompt": true, "temperature": 0.3] }, isFree: true)
    }
}
