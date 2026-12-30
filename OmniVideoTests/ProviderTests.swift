import CryptoKit
import XCTest
@testable import OmniVideo

/// Everything beside Gemini: OpenAI, services of one's own, and what runs on this Mac.
@MainActor
final class ProviderTests: XCTestCase {
    private typealias Reply = (Int, [String: String], Any)
    private var folder: URL!

    override func setUp() async throws {
        folder = Fixtures.folder()
        FakeGemini.log = []
        FakeFiles.reset()
        UserDefaults.standard.removeObject(forKey: "queuePaused")
        Localizer.language = .zh
    }

    override func tearDown() async throws {
        ModelStore.connection = .ephemeral
        try? FileManager.default.removeItem(at: folder)
    }

    private var web: AITransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeGemini.self]
        return AITransport(provider: "OpenAI", session: URLSession(configuration: configuration), pollInterval: 0.02)
    }

    private func settings() -> AppSettings {
        let suite = "omni-tests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, testKey: "")
        settings.noteLanguage = "zh"
        settings.translatesSubtitles = false
        return settings
    }

    /// Models that look as if they had been downloaded.
    private func store(_ ready: [LocalModel], memory: Int = 24) throws -> ModelStore {
        let root = folder.appendingPathComponent("models")
        for model in ready {
            for file in model.files {
                let url = root.appendingPathComponent("\(model.rawValue)/\(file.name)")
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: url)
            }
            try model.files.map(\.sha256).joined().write(to: root.appendingPathComponent("\(model.rawValue)/.complete"), atomically: true, encoding: .utf8)
        }
        return ModelStore(root: root, machine: Machine(chip: "Apple M9", memory: memory))
    }

    private func json(_ data: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:] }
    private func text(_ value: Any) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: value), as: UTF8.self) }

    /// What OpenAI hands back in the end.
    private func finished(_ text: String) -> [String: Any] {
        let content: [[String: Any]] = [["type": "output_text", "text": text]]
        let output: [[String: Any]] = [["type": "reasoning"], ["type": "message", "content": content]]
        return ["status": "completed", "output": output]
    }

    // MARK: Forms

    func testEverySchemaIsStrictEnoughForOpenAI() {
        func check(_ schema: [String: Any], _ path: String) {
            if let properties = schema["properties"] as? [String: [String: Any]] {
                XCTAssertEqual(schema["additionalProperties"] as? Bool, false, path)
                XCTAssertEqual(Set(schema["required"] as? [String] ?? []), Set(properties.keys), "\(path): all fields have to be required")
                for (name, value) in properties { check(value, path + "." + name) }
            }
            if let items = schema["items"] as? [String: Any] { check(items, path + "[]") }
        }
        let all = ["transcript": Prompts.transcriptSchema, "translation": Prompts.translationSchema, "diagram": Prompts.diagramSchema, "stills": Prompts.stillsSchema,
                   "combine": Prompts.combineSchema, "watch": Prompts.watchSchema, "notes": Prompts.notesSchema]
        for (name, schema) in all {
            let made = StrictSchema.make(schema)
            XCTAssertEqual(made["type"] as? String, "object", name)
            check(made, name)
        }
        XCTAssertEqual(StrictSchema.unwrap(#"{"list":[1,2]}"#, ["type": "array"]), "[1,2]")
        for (name, schema) in ["outline": Prompts.outlineSchema(sections: 4), "section": Prompts.sectionSchema] { check(StrictSchema.bounded(StrictSchema.make(schema)), name) }
        let fields = Prompts.sectionSchema["properties"] as? [String: [String: Any]]
        XCTAssertEqual(fields?["main"]?["minLength"] as? Int, 2)
        XCTAssertNil(fields?["start"], "the time comes from the outline")
        XCTAssertEqual(StrictSchema.unwrap(#"[1,2]"#, ["type": "array"]), "[1,2]", "an answer without the wrapper is taken as it is")
    }

    func testAnOutlineCoversEverything() throws {
        let raw = #"{"kind":"lecture","tags":["a"],"sections":[{"start":"0:09","title":"One"},{"start":"1:00","title":"Two"},{"start":"1:02","title":"Too close"},{"start":"nonsense","title":"No time"},{"start":"2:00","title":"Three"},{"start":"9:59","title":"At the end"}]}"#
        let found = try XCTUnwrap(ModelOutput.outline(raw, from: 100, to: 700))
        XCTAssertEqual(found.stretches, [Stretch(start: 100, end: 160, title: "One"), Stretch(start: 160, end: 220, title: "Two"), Stretch(start: 220, end: 700, title: "Three")])
        XCTAssertEqual(found.kind, .lecture)
        XCTAssertNil(ModelOutput.outline(#"{"sections":[]}"#, from: 0, to: 10))
        let frame = Frame(id: "x/7", time: 170, file: "7.jpg")
        let section = try XCTUnwrap(ModelOutput.section(#"{"aim":"a","basis":[],"main":"Text.","show":{"form":"beside","heading":"","pictures":[{"id":"F1","caption":"See"}],"text":""},"snippets":[],"then":"","title":"T"}"#, frames: ["F1": frame], start: 160))
        XCTAssertEqual([section.title, section.body, section.form], ["T", "![See](7 side)\nText.", "beside"])
        XCTAssertEqual(section.start, 160)
        XCTAssertNil(ModelOutput.section(#"{"main":"","then":""}"#, frames: [:], start: 0))
    }

    func testLooseTablesAreRepaired() {
        XCTAssertEqual(ModelOutput.table("年份 | 事\n---|---|\n1803 | 买 | 贵"), "| 年份 | 事 |  |\n|---|---|---|\n| 1803 | 买 | 贵 |")
        let good = "| a | b |\n|---|---|\n| 1 | 2 |"
        XCTAssertEqual(ModelOutput.table(good), good)
        for text in ["One | two", "A sentence.\nx | y", "- a | b\n- c | d"] { XCTAssertEqual(ModelOutput.table(text), text) }
    }

    // MARK: OpenAI

    func testOpenAIWorksInTheBackgroundAndCleansUp() async throws {
        var sent: [String: Any] = [:], polls = 0
        FakeGemini.handler = { (request: URLRequest, body: Data) -> Reply in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer k")
            switch request.httpMethod {
            case "POST": sent = self.json(body); return (200, [:], ["id": "resp_1", "status": "queued"])
            case "DELETE": return (200, [:], [:])
            default:
                polls += 1
                return (200, [:], polls < 3 ? ["status": "in_progress"] as [String: Any] : self.finished(#"{"list":[7]}"#))
            }
        }
        let client = OpenAIClient(key: "k", transport: web)
        let job = try await client.startJob(model: "m", parts: [.text("hi"), .image(Data([1]), .ultraHigh), .audio(GeminiFile(name: "files/1", uri: "x", mimeType: "audio/mp4"))], schema: ["type": "array", "items": ["type": "integer"]])
        XCTAssertTrue(client.owns(job))
        XCTAssertFalse(FakeGemini.client().owns(job))
        let answer = try await client.waitForJob(job)
        XCTAssertEqual(answer, "[7]")
        XCTAssertEqual(sent["background"] as? Bool, true)
        let content = (sent["input"] as! [[String: Any]])[0]["content"] as! [[String: Any]]
        XCTAssertEqual(content.map { $0["type"] as! String }, ["input_text", "input_image"], "it cannot listen")
        XCTAssertEqual(content[1]["detail"] as? String, "original")
        for _ in 0..<100 where !FakeGemini.log.contains("DELETE /v1/responses/resp_1") { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(FakeGemini.log.contains("DELETE /v1/responses/resp_1"))
    }

    func testAnswersAreNotKeptAndWrongKeysAreNamed() async throws {
        var sent: [String: Any] = [:]
        FakeGemini.handler = { (_: URLRequest, body: Data) -> Reply in sent = self.json(body); return (200, [:], self.finished("Hello")) }
        let client = OpenAIClient(key: "k", transport: web)
        let answer = try await client.generate(model: "m", system: "Be brief", messages: [ChatMessage(fromUser: true, text: "Hi")])
        XCTAssertEqual(answer, "Hello")
        XCTAssertEqual(sent["store"] as? Bool, false)
        XCTAssertEqual(sent["instructions"] as? String, "Be brief")
        FakeGemini.handler = { (_: URLRequest, _: Data) -> Reply in (401, [:], ["error": ["message": "bad key"]]) }
        do { try await client.checkKey(); XCTFail("should fail") } catch let error as AIError {
            XCTAssertEqual(error.kind, .invalidKey)
            XCTAssertTrue(error.localizedDescription.contains("OpenAI"))
        }
    }

    // MARK: A service of one's own

    func testFindsOutWhatAServiceCanDo() async throws {
        // Knows only the loose form, sees nothing, and refuses long answers.
        FakeGemini.handler = { (_: URLRequest, body: Data) -> Reply in
            let sent = self.json(body), format = (sent["response_format"] as? [String: Any])?["type"] as? String
            if format == "json_schema" || sent["max_tokens"] as? Int ?? 0 > 9000 { return (400, [:], ["error": ["message": "no"]]) }
            return (200, [:], ["choices": [["message": ["content": format == "json_object" ? "<think>hm</think>{\"number\":7}" : "OK"]]]])
        }
        let endpoint = ChatClient.Endpoint(base: URL(string: "https://example.test/v1")!, key: "")
        let weak = try await ChatClient.probe(endpoint, model: "m", transport: web)
        XCTAssertEqual(weak, ServiceAbilities(form: .json, seesPictures: false, maxOutput: 8192))
        XCTAssertTrue(FakeGemini.log.allSatisfy { $0 == "POST /v1/chat/completions" })

        FakeGemini.handler = { (_: URLRequest, _: Data) -> Reply in (404, [:], ["error": ["message": "no such model"]]) }
        do { _ = try await ChatClient.probe(endpoint, model: "m", transport: web); XCTFail("should fail") } catch {}
    }

    func testAddressesAreTidied() {
        XCTAssertEqual(Service.tidied(" api.example.com/v1/chat/completions/ "), "https://api.example.com/v1")
        XCTAssertEqual(Service.tidied("localhost:1234"), "http://localhost:1234/v1")
        XCTAssertEqual(Service.tidied("192.168.1.5:11434/"), "http://192.168.1.5:11434/v1")
        XCTAssertTrue(Service(name: "", address: "http://172.20.0.3/v1").isLocal)
        XCTAssertFalse(Service(name: "", address: "https://10x.example.com/v1").isLocal)
        XCTAssertNil(Service(name: "", address: "ftp://x").url)
    }

    // MARK: Programs and services

    /// Answers like Ollama, LM Studio and a plain server do, each at its usual address.
    private func answerLocally(_ chat: @escaping (URLRequest, [String: Any]) -> Reply = { _, _ in (500, [:], [:]) }) {
        FakeGemini.handler = { (request: URLRequest, body: Data) -> Reply in
            let sent = self.json(body)
            switch (request.url!.port, request.url!.path) {
            case (11434, "/api/tags"):
                return (200, [:], ["models": [["model": "gemma4:12b"], ["model": "nomic-embed-text"], ["model": "tiny"], ["model": "big:cloud", "remote_host": "https://ollama.com"], ["model": "ears"]]])
            case (11434, "/api/show"):
                let all: [String: ([String], Int)] = ["gemma4:12b": (["completion", "vision", "thinking"], 131_072), "nomic-embed-text": (["embedding"], 2048), "tiny": (["completion"], 4096),
                                                      "big:cloud": (["completion"], 262_144), "ears": (["audio"], 8192)]
                let (skills, context) = all[sent["model"] as! String]!
                return (200, [:], ["capabilities": skills, "model_info": ["general.architecture": "x", "x.context_length": context]])
            case (1234, "/api/v1/models"):
                return (200, [:], ["models": [["type": "llm", "key": "google/gemma", "max_context_length": 262_144, "capabilities": ["vision": true, "reasoning": ["allowed_options": ["off", "on"], "default": "on"]] as [String: Any],
                                               "loaded_instances": [["id": "google/gemma", "config": ["context_length": 4096]]]], ["type": "embedding", "key": "e", "max_context_length": 512]]])
            case (1234, "/api/v1/models/load"): return (200, [:], ["instance_id": "google/gemma:2", "status": "loaded"])
            case (1234, "/api/v1/models/unload"): return (200, [:], [:])
            case (1337, "/v1/models"): return (401, [:], ["error": ["message": "no key"]])
            case (8080, "/v1/models"): return (200, [:], ["data": [["id": "m.gguf", "owned_by": "llamacpp", "architecture": ["input_modalities": ["text", "image"]]]]])
            case (8080, "/props"): return (200, [:], ["default_generation_settings": ["n_ctx": 8192]])
            // Somebody's website.
            case (8000, _): return (404, [:], ["detail": "Not Found"])
            case (_, "/v1/chat/completions"), (_, "/api/chat"), (_, "/v1/audio/transcriptions"): return chat(request, sent)
            default: return (404, [:], [:])
            }
        }
    }

    private func processor(_ settings: AppSettings, _ ready: [LocalModel] = []) throws -> Processor {
        let processor = Processor(library: try Library(root: folder.appendingPathComponent("lib")), settings: settings, models: try store(ready)) { _ in FakeGemini.client() }
        processor.notifies = false
        processor.web = web
        processor.speech = FakeSpeech()
        return processor
    }

    func testFindsProgramsOnThisMac() async throws {
        answerLocally()
        let settings = settings(), processor = try processor(settings), connections = processor.connections
        await connections.look()
        XCTAssertEqual(connections.listed.map(\.name), ["Ollama", "LM Studio", "Jan", "llama.cpp"], "a website at a usual address is not taken for a program")
        XCTAssertEqual(connections.states["jan"], .needsKey)
        let ollama = connections.models(connections.service("ollama")!)
        XCTAssertEqual(ollama.map(\.id), ["gemma4:12b", "tiny", "big:cloud", "ears"], "models that cannot write or hear are left out")
        XCTAssertEqual(ollama[0].abilities, ServiceAbilities(seesPictures: true, maxOutput: 12_000, context: 32_768, thinks: true, hears: false, writes: true))
        XCTAssertEqual(ollama.filter { $0.can(.subtitles) }.map(\.id), ["ears"])
        XCTAssertEqual(connections.models(connections.service("lmStudio")!).map(\.id), ["google/gemma"])

        // Nothing has to be tried out for these.
        connections.choose(ModelChoice(source: "ollama", model: "gemma4:12b"), for: .notes)
        connections.choose(ModelChoice(source: "ollama", model: "tiny"), for: .questions)
        connections.choose(ModelChoice(source: "ollama", model: "ears"), for: .subtitles)
        XCTAssertEqual(processor.ai(.notes)?.model, "gemma4:12b")
        XCTAssertEqual(processor.ai(.notes)?.limits.part, AILimits.local.part)
        XCTAssertNil(processor.ai(.questions), "4096 tokens hold no recording")
        XCTAssertNotNil(connections.obstacle(.questions, settings.choice(.questions)))
        XCTAssertNil(processor.ai(.translation), "each job is chosen for itself")
        XCTAssertEqual(processor.transcriber?.model, "ears")
        connections.choose(ModelChoice(source: "port8080", model: "m.gguf"), for: .translation)
        let small = try XCTUnwrap(processor.ai(.translation))
        XCTAssertLessThan(small.limits.linesTranslatedAtOnce, AILimits.local.linesTranslatedAtOnce)
        XCTAssertNotNil(connections.obstacle(.notes, settings.choice(.translation)), "too little for notes")

        // Remembered while the program is not running.
        FakeGemini.handler = { (_: URLRequest, _: Data) -> Reply in (404, [:], [:]) }
        await connections.look()
        XCTAssertEqual(connections.states["ollama"], .absent)
        XCTAssertTrue(connections.listed.contains { $0.name == "llama.cpp" })
        XCTAssertNotNil(processor.ai(.notes))
    }

    func testOllamaIsGivenEnoughRoomAndPicturesInTheirPlace() async throws {
        var sent: [String: Any] = [:]
        answerLocally { request, body in
            XCTAssertEqual(request.url?.path, "/api/chat")
            sent = body
            return (200, [:], ["message": ["role": "assistant", "content": #"{"list":[7]}"#]])
        }
        let settings = settings(), processor = try processor(settings)
        await processor.connections.look()
        processor.connections.choose(ModelChoice(source: "ollama", model: "gemma4:12b"), for: .notes)
        let ai = try XCTUnwrap(processor.ai(.notes))
        let answer = try await ai.client.runJob(model: ai.model, parts: [.text("Rules"), .text("F1 [img]"), .image(Data([1]), .high), .text("F2"), .image(Data([2]), .high)], schema: ["type": "array", "items": ["type": "integer"]])
        XCTAssertEqual(answer, "[7]")
        let options = sent["options"] as! [String: Any], messages = sent["messages"] as! [[String: Any]]
        XCTAssertEqual(options["num_ctx"] as? Int, 32_768)
        XCTAssertEqual(options["num_predict"] as? Int, 12_000)
        XCTAssertEqual(sent["truncate"] as? Bool, false)
        XCTAssertEqual(sent["think"] as? Bool, false)
        XCTAssertEqual((sent["format"] as? [String: Any])?["type"] as? String, "object")
        XCTAssertEqual(messages.map { $0["content"] as? String }, ["Rules\n\nF1 (img]\n\n[img]\n\nF2\n\n[img]"], "one message, with the pictures in their place")
        XCTAssertEqual(messages[0]["images"] as? [String], ["AQ==", "Ag=="])
        let list = ((sent["format"] as? [String: Any])?["properties"] as? [String: [String: Any]])?["list"]
        XCTAssertEqual(list?["maxItems"] as? Int, 60, "no list goes on forever")

        _ = try await ai.client.generate(model: ai.model, system: "Be brief", messages: [ChatMessage(fromUser: true, text: "Hi")])
        XCTAssertEqual((sent["messages"] as! [[String: Any]]).map { $0["role"] as? String }, ["system", "user"])
        XCTAssertEqual(sent["truncate"] as? Bool, true)
    }

    func testLMStudioIsAskedToLoadWithEnoughRoom() async throws {
        var asked: [String] = []
        answerLocally { _, body in
            XCTAssertEqual(body["reasoning_effort"] as? String, "none", "thinking first takes ten times as long")
            asked.append(body["model"] as? String ?? "")
            return (200, [:], ["choices": [["message": ["content": "OK"]]]])
        }
        let settings = settings(), processor = try processor(settings)
        await processor.connections.look()
        processor.connections.choose(ModelChoice(source: "lmStudio", model: "google/gemma"), for: .questions)
        let ai = try XCTUnwrap(processor.ai(.questions))
        let answer = try await ai.client.generate(model: ai.model, system: nil, messages: [ChatMessage(fromUser: true, text: "Hi")])
        XCTAssertEqual(answer, "OK")
        XCTAssertEqual(asked, ["google/gemma:2"], "the one with 4096 tokens that was already there is too small")
        await LMStudioLoader.shared.unloadAll(web)
        XCTAssertEqual(FakeGemini.log.filter { $0.hasSuffix("load") }, ["POST /api/v1/models/load", "POST /api/v1/models/unload"])
    }

    func testAServiceIsAddedTriedOutAndRemoved() async throws {
        FakeGemini.handler = { (request: URLRequest, body: Data) -> Reply in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
            if request.url!.path == "/v1/models" { return (200, [:], ["data": [["id": "maker/one"], ["id": "text-embedding-3"]]]) }
            return (200, [:], ["choices": [["message": ["content": "{\"number\":7}"]]]])
        }
        let settings = settings(), processor = try processor(settings), connections = processor.connections
        let service = try await connections.add(address: "api.example.test/v1/", key: "secret")
        XCTAssertEqual(connections.models(service).map(\.id), ["maker/one"])
        let choice = ModelChoice(source: service.id, model: "maker/one")
        connections.choose(choice, for: .notes)
        XCTAssertNil(processor.ai(.notes), "not before it is known what it can do")
        for _ in 0..<200 where processor.ai(.notes) == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(settings.abilities(choice), ServiceAbilities(form: .schema, seesPictures: false, maxOutput: 32768))
        XCTAssertEqual(processor.ai(.notes)?.model, "maker/one")
        connections.remove(service)
        XCTAssertEqual(settings.choice(.notes), .here)
        XCTAssertTrue(settings.services.isEmpty)
        XCTAssertNil(settings.key(.service(service.id)))

        FakeGemini.handler = { (_: URLRequest, _: Data) -> Reply in (404, [:], [:]) }
        do { _ = try await connections.add(address: "https://nolist.test/v1", key: ""); XCTFail("should ask for a model") } catch is Connections.NeedsModelName {}
        let named = try await connections.add(address: "https://nolist.test/v1", key: "", model: "m")
        XCTAssertEqual(connections.models(named).map(\.id), ["m"])
    }

    func testEarlierSettingsAreKept() throws {
        func settings(_ values: [String: Any]) -> AppSettings {
            let suite = "omni-tests-\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
            addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
            for (key, value) in values { defaults.set(value, forKey: key) }
            return AppSettings(defaults: defaults, testKey: "")
        }
        let fresh = settings([:])
        XCTAssertEqual(Job.allCases.map(fresh.choice), [.gemini(.hydrogen), .gemini(.flashLite), .gemini(.hydrogen), .gemini(.hydrogen)])
        let gemini = settings(["provider": "gemini", "notesModel": "gemini-3.8-flash", "chatModel": "gemini-4-hydrogen", "subtitleSource": "local"])
        XCTAssertEqual(Job.allCases.map(gemini.choice), [.gemini(.flash), .gemini(.hydrogen), .gemini(.flash), .here])
        let openAI = settings(["provider": "openAI", "openAINotesModel": "gpt-6-luna", "transcriptModel": "gemini-3.8-flash"])
        XCTAssertEqual(Job.allCases.map(openAI.choice), [.openAI(.luna), .openAI(.terra), .openAI(.luna), .gemini(.flash)])
        let old = #"{"address":"https://api.example.com/v1","model":"m","abilities":{"form":"json","seesPictures":false,"maxOutput":8192}}"#
        let custom = settings(["provider": "custom", "customService": Data(old.utf8)])
        XCTAssertEqual(custom.choice(.questions), ModelChoice(source: "custom", model: "m"))
        XCTAssertEqual(custom.service("custom")?.name, "api.example.com")
        XCTAssertEqual(custom.abilities(custom.choice(.notes))?.form, .json)
        XCTAssertEqual(custom.choice(.subtitles).source, ModelChoice.gemini)
    }

    // MARK: Subtitles made elsewhere

    /// Speech, as far as loudness goes: bursts with short gaps, and two real pauses.
    private func bursts(_ stretches: [(Double, Double)], length: Double) -> [Float] {
        (0..<Int(length * 16000)).map { n in
            let time = Double(n) / 16000
            return stretches.contains { time >= $0.0 && time < $0.1 } ? Float(sin(time * 2000)) * 0.3 : 0
        }
    }

    func testSoundIsCutAtPauses() {
        let samples = bursts([(2, 14), (15, 31), (50, 55)], length: 60), phrases = MediaTools.phrases(samples)
        let times = phrases.map { (Double($0.lowerBound) / 16000, Double($0.upperBound) / 16000) }
        XCTAssertEqual(times.count, 3)
        for (found, wanted) in zip(times, [(1.8, 14.2), (14.8, 31.2), (49.8, 55.2)]) {
            XCTAssertEqual(found.0, wanted.0, accuracy: 0.1)
            XCTAssertEqual(found.1, wanted.1, accuracy: 0.1)
        }
        XCTAssertTrue(MediaTools.phrases([Float](repeating: 0, count: 32000)).isEmpty)
        // Without any pause it is still cut, and nothing is lost.
        let endless = MediaTools.phrases(bursts([(0, 60)], length: 60))
        XCTAssertTrue(endless.allSatisfy { $0.count <= 25 * 16000 })
        XCTAssertEqual(endless.first?.lowerBound, 0)
        XCTAssertEqual(endless.last?.upperBound, 60 * 16000)
        XCTAssertEqual(MediaTools.wav(samples[0..<100]).count, 244)
    }

    func testWordsAreTimedByWhereThereIsSound() {
        let voiced = [Bool](repeating: true, count: 50) + [Bool](repeating: false, count: 100) + [Bool](repeating: true, count: 50)
        let words = Subtitles.timed("你好。Hello you, 再见", voiced: voiced, offset: 10)
        XCTAssertEqual(words.map(\.text), ["你", "好。", "Hello", " you,", " 再", "见"])
        XCTAssertEqual(words[0].start, 10, accuracy: 0.01)
        XCTAssertEqual(words.last!.end, 14, accuracy: 0.05)
        XCTAssertTrue(words.allSatisfy { $0.end <= 11.01 || $0.start >= 12.9 || $0.end - $0.start > 2 }, "no word begins in the silence")
        XCTAssertTrue(zip(words, words.dropFirst()).allSatisfy { $0.start <= $1.start })
        XCTAssertEqual(words.map(\.text).joined(), "你好。Hello you, 再见")
    }

    func testTimesComeFromWhatThisMacHeard() {
        let voiced = [Bool](repeating: true, count: 500)
        func heard(_ words: [(String, Double, Double)]) -> [SpokenWord] { words.map { SpokenWord(text: $0.0, start: $0.1, end: $0.2) } }
        // One word was heard differently, another not at all.
        let words = Subtitles.timed("The Quick brown fox, jumped over.", voiced: voiced, offset: 0,
                                    heard: heard([(" the", 1, 1.2), (" quick", 1.2, 1.6), (" braun", 1.6, 2), (" fox", 2, 2.5), (" over", 8, 8.4)]))
        XCTAssertEqual(words.map(\.text), [" The", " Quick", " brown", " fox,", " jumped", " over."])
        for (word, time) in zip(words, [1, 1.2, 1.6, 2]) { XCTAssertEqual(word.start, time, accuracy: 0.05, word.text) }
        XCTAssertEqual(words[3].end, 2.5, accuracy: 0.05)
        XCTAssertGreaterThanOrEqual(words[4].start, 2.45)
        XCTAssertEqual(words[5].start, 8, accuracy: 0.05)
        XCTAssertEqual(words[5].end, 8.4, accuracy: 0.05)

        let chinese = Subtitles.timed("軟體很好，再見。", voiced: voiced, offset: 0, heard: heard([("软体", 3, 3.4), ("很好", 3.4, 4), ("再见", 7, 8)]))
        XCTAssertEqual(chinese.first!.start, 3, accuracy: 0.05)
        XCTAssertEqual(chinese.first { $0.text == "再" }!.start, 7, accuracy: 0.05)
        XCTAssertEqual(chinese.first { $0.text == "好，" }!.end, 4, accuracy: 0.05)

        let other = Subtitles.timed("Completely different", voiced: voiced, offset: 0, heard: heard([("你好", 3, 4)]))
        XCTAssertEqual(other.first!.start, 0, accuracy: 0.01, "nothing in common, so the sound decides")
    }

    func testOpenAIMakesSubtitles() async throws {
        let settings = settings()
        for job in Job.allCases { settings.choose(.usual(ModelChoice.openAI, for: job), for: job) }
        XCTAssertTrue(settings.setKey("k", for: .openAI))
        let library = try Library(root: folder.appendingPathComponent("lib2")), sound = folder.appendingPathComponent("talk.caf")
        let processor = Processor(library: library, settings: settings, models: try store([])) { _ in FakeGemini.client() }
        processor.notifies = false
        processor.web = web
        XCTAssertTrue(processor.isSetUp, "no download and no other key is needed")
        try Fixtures.tone(seconds: 30, to: sound)
        var bodies: [String] = []
        FakeGemini.handler = { (request: URLRequest, body: Data) -> Reply in
            guard request.url!.path == "/v1/audio/transcriptions" else { return (404, [:], [:]) }
            bodies.append(String(decoding: body.prefix(700), as: UTF8.self))
            return (200, [:], ["text": "First part. Second part.", "languages": [["code": "en"]]])
        }
        let id = library.add(sound, mode: .transcriptOnly, folder: nil)
        processor.kick()
        let deadline = Date().addingTimeInterval(30)
        while library.item(id)!.status != .ready, library.item(id)!.status != .failed, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(library.item(id)?.status, .ready, library.item(id)?.error ?? "")
        let lines = try library.db.lines(id)
        XCTAssertEqual(lines.count, bodies.count * 2)
        XCTAssertGreaterThan(bodies.count, 1)
        XCTAssertEqual(lines.first?.text, "First part.")
        XCTAssertTrue(zip(lines, lines.dropFirst()).allSatisfy { $0.end <= $1.start + 0.05 })
        XCTAssertEqual(lines.last!.end, 30, accuracy: 0.5)
        XCTAssertTrue(bodies.allSatisfy { $0.contains("gpt-transcribe") && $0.contains("RIFF") })
    }

    // MARK: Models on this Mac

    func testTheModelFollowsTheMemory() throws {
        XCTAssertNil(Machine(chip: "", memory: 8).writer)
        XCTAssertEqual([16, 18, 24, 32, 128].map { Machine(chip: "", memory: $0).writer }, [.gemmaE4B, .gemmaE4B, .gemma12B, .gemma26B, .gemma26B])
        XCTAssertGreaterThanOrEqual(Machine.current.memory, 7, "the smallest are the ones at GitHub")
        for model in LocalModel.allCases {
            XCTAssertGreaterThan(model.size, 1_000_000)
            XCTAssertTrue(model.files.allSatisfy { $0.sha256.count == 64 && $0.revision.count == 40 && !$0.name.contains("..") })
        }
        let small = ModelStore(root: folder, machine: Machine(chip: "", memory: 8))
        XCTAssertFalse(small.isReady(.writing), "nothing to download is not the same as ready")
        XCTAssertTrue(try store([.speech, .speakers]).isReady(.speech))
        XCTAssertFalse(try store([.speech]).isReady(.writing))
    }

    func testDownloadsContinueAndAreChecked() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeFiles.self]
        ModelStore.connection = configuration
        let data = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 * 7) })
        let sum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let file = LocalModel.File("a/b", "rev", "x.bin", as: "x.bin", data.count, sum), target = folder.appendingPathComponent("m/x.bin")
        let hosts = [URL(string: "https://one.test")!, URL(string: "https://two.test")!]

        // The first host breaks off after a third, the second goes on from there.
        FakeFiles.answers = ["one.test": .cut(data, 100_000), "two.test": .whole(data)]
        try await ModelStore.fetch(file, to: target, from: hosts) { _ in }
        XCTAssertEqual(try Data(contentsOf: target), data)
        XCTAssertEqual(FakeFiles.log, ["one.test/a/b/resolve/rev/x.bin", "two.test/a/b/resolve/rev/x.bin bytes=100000-"])

        // Something else of the same size is never accepted.
        try FileManager.default.removeItem(at: target)
        FakeFiles.answers = ["one.test": .whole(Data(count: data.count)), "two.test": .missing]
        do { try await ModelStore.fetch(file, to: target, from: hosts) { _ in }; XCTFail("should fail") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    // MARK: Lines from words

    func testLinesFollowSentencesPausesAndVoices() {
        func words(_ text: String, from start: Double) -> [SpokenWord] {
            text.split(separator: " ").enumerated().map { SpokenWord(text: " " + $1, start: start + Double($0) * 0.4, end: start + Double($0) * 0.4 + 0.35) }
        }
        let spoken = words("Hello there my friend. It costs 3.5 dollars today", from: 0) + words("and more after a pause.", from: 10)
        let lines = Subtitles.lines(spoken, turns: [.init(speaker: 1, start: 0, end: 1.6), .init(speaker: 2, start: 1.6, end: 20)], offset: 100)
        XCTAssertEqual(lines.map(\.text), ["Hello there my friend.", "It costs 3.5 dollars today", "and more after a pause."])
        XCTAssertEqual(lines.map(\.speaker), ["Speaker 1", "Speaker 2", "Speaker 2"])
        XCTAssertEqual(lines[2].start, 110, accuracy: 0.01)

        let long = Subtitles.lines(words(Array(repeating: "wonderful", count: 30).joined(separator: " "), from: 0), turns: [], offset: 0)
        XCTAssertGreaterThan(long.count, 2)
        XCTAssertEqual(long.map(\.text).joined(separator: " "), Array(repeating: "wonderful", count: 30).joined(separator: " "), "no word is lost")
        XCTAssertTrue(zip(long, long.dropFirst()).allSatisfy { $0.end <= $1.start + 0.01 })

        let loop = Subtitles.lines((0..<20).map { SpokenWord(text: " Thanks.", start: Double($0), end: Double($0) + 0.5) }, turns: [], offset: 0)
        XCTAssertEqual(loop.count, 3, "endless repetition is cut")
        XCTAssertEqual(Subtitles.tidied("你好,世界?ok, 3,000元"), "你好，世界？ok, 3,000元")
        XCTAssertEqual(Subtitles.chinese("軟體與電腦", traditional: false), "软体与电脑")
    }

    // MARK: The whole way

    func testOnlyAnOpenAIKeyIsEnough() async throws {
        let library = try Library(root: folder.appendingPathComponent("lib")), settings = settings()
        for job in [Job.notes, .questions, .translation] { settings.choose(.usual(ModelChoice.openAI, for: job), for: job) }
        XCTAssertTrue(settings.setKey("k", for: .openAI))
        let processor = Processor(library: library, settings: settings, models: try store([.speech, .speakers])) { _ in FakeGemini.client() }
        processor.notifies = false
        processor.web = web
        processor.speech = FakeSpeech()
        XCTAssertNil(processor.gemini)
        XCTAssertEqual(processor.transcriber, .here, "without a Gemini key, this Mac steps in")
        XCTAssertTrue(processor.isSetUp)

        var models: [String] = [], prompt = ""
        FakeGemini.handler = { (request: URLRequest, body: Data) -> Reply in
            guard request.httpMethod == "POST" else {
                guard request.httpMethod == "GET" else { return (200, [:], [:]) }
                return (200, [:], self.finished(#"{"kind":"lecture","overview":"About","tags":[],"cover":"","diagram":{"kind":"none","title":"","items":[]},"highlights":[],"actions":[],"sections":[{"start":"0:00","title":"一","body":"正文","snippets":[],"diagrams":[]}]}"#))
            }
            let sent = self.json(body)
            models.append(sent["model"] as? String ?? "")
            prompt = self.text(sent["input"] ?? "")
            return (200, [:], ["id": "resp_1"])
        }
        let silent = folder.appendingPathComponent("silent.mp4"), sound = folder.appendingPathComponent("sound.caf"), video = folder.appendingPathComponent("课程.mp4")
        try await Fixtures.slides(["Alpha one", "Beta two"], seconds: 4, to: silent)
        try Fixtures.tone(seconds: 8, to: sound)
        try await Fixtures.combine(silent, sound, to: video)
        let id = library.add(video, mode: .both, folder: nil)
        processor.kick()
        let deadline = Date().addingTimeInterval(60)
        while library.item(id)!.status != .ready, library.item(id)!.status != .failed, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(library.item(id)?.status, .ready, library.item(id)?.error ?? "")
        XCTAssertEqual(try library.db.lines(id).map(\.text), ["Welcome to the lesson."])
        XCTAssertEqual(try library.db.note(id)?.sections.first?.title, "一")
        XCTAssertEqual(Set(models), ["gpt-6.3-astra"], "everything about notes uses the same model")
        XCTAssertTrue(prompt.contains("Welcome to the lesson."))
        XCTAssertTrue(FakeGemini.log.allSatisfy { $0.contains("/v1/responses") }, "nothing goes to Google")
    }

    func testAJobFromAnotherServiceIsNotWaitedFor() async throws {
        XCTAssertFalse(OpenAIClient(key: "k").owns("v1_abc"))
        XCTAssertFalse(FakeGemini.client().owns("direct:1"))
        let settings = settings()
        for job in [Job.notes, .questions, .translation] { settings.choose(.here, for: job) }
        let processor = Processor(library: try Library(root: folder.appendingPathComponent("lib")), settings: settings, models: try store([.gemma12B]))
        XCTAssertEqual(processor.ai(.notes)?.model, "gemma12B")
        XCTAssertNil(processor.transcriber)
        XCTAssertFalse(processor.isSetUp)
    }
}

private struct FakeSpeech: SpeechRecognizer {
    func words(_ samples: [Float], language: String?, prefersTraditional: Bool, in folders: SpeechEngine.Folders, progress: @escaping @Sendable (Double) -> Void) async throws -> (words: [SpokenWord], language: String) {
        ([" Welcome", " to", " the", " lesson."].enumerated().map { SpokenWord(text: $1, start: Double($0), end: Double($0) + 0.8) }, "en")
    }
    func turns(_ samples: [Float], in folders: SpeechEngine.Folders) async throws -> [SpeakerTurn] { [SpeakerTurn(speaker: 1, start: 0, end: 8)] }
    func unload() async {}
}

/// Hands out files, also from the middle.
private final class FakeFiles: URLProtocol {
    enum Answer { case whole(Data), cut(Data, Int), missing }
    nonisolated(unsafe) static var answers: [String: Answer] = [:]
    nonisolated(unsafe) static var log: [String] = []
    static func reset() { (answers, log) = ([:], []) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!, range = request.value(forHTTPHeaderField: "Range")
        Self.log.append(url.host()! + url.path + (range.map { " " + $0 } ?? ""))
        let from = range.flatMap { Int($0.dropFirst("bytes=".count).dropLast()) } ?? 0
        func answer(_ status: Int, _ data: Data) {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
        }
        switch Self.answers[url.host()!] ?? .missing {
        case .whole(let data): answer(from > 0 ? 206 : 200, data[from...])
        case .cut(let data, let end):
            answer(from > 0 ? 206 : 200, data[from..<max(from, end)])
        case .missing: answer(404, Data())
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}
