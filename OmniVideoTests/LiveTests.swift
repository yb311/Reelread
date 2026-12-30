import PDFKit
import XCTest
@testable import OmniVideo

/// Checks on a copy of a real library. They only run when asked for, through the environment:
/// TEST_RUNNER_OMNI_COPY (the copy) and, to have the notes written again at a cost, TEST_RUNNER_OMNI_REDO=1.
@MainActor
final class LiveTests: XCTestCase {
    func testNotesOnACopy() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let root = env["OMNI_COPY"] else { throw XCTSkip("no library given") }
        let library = try Library(root: URL(fileURLWithPath: root))
        let id = try XCTUnwrap(library.items.first).id
        if env["OMNI_REDO"] == "1" {
            // The key stays where it is: the app reads it as always, and macOS asks the user first.
            let settings = AppSettings()
            guard settings.apiKey != nil else { return XCTFail("no access to the key") }
            print("model", settings.choice(.notes).model, "language", settings.noteLanguageName, "length", settings.length.rawValue)
            let processor = Processor(library: library, settings: settings)
            processor.notifies = false
            processor.redo(.notes, id)
            for _ in 0..<1200 where [.queued, .working].contains(library.item(id)!.status) { try await Task.sleep(for: .seconds(1)) }
            let deck = CardDeck(document: VideoDocument(id: id, library: library), library: library)
            if env["OMNI_CARDS"] == "1" { deck.make(ai: processor.ai(.notes), language: settings.noteLanguageName) }
            while deck.isWriting { try await Task.sleep(for: .milliseconds(200)) }
            XCTAssertNil(deck.error)
            for card in deck.cards { print("CARD", card.time.map { Timecode.string($0) } ?? "-", card.question, "=>", card.answer.replacing("\n", with: " / ")) }
            for (_, usage, day) in try library.db.usage(id) { print("COST", usage.model, usage.input, usage.output, usage.cost(on: day) ?? -1) }
        }
        let item = library.item(id)!
        XCTAssertEqual(item.status, .ready, item.error ?? "")
        let frames = Dictionary(uniqueKeysWithValues: try library.db.frames(id).map { ($0.id, $0) })
        let pdf = try Exporter.pdf(item, XCTUnwrap(library.db.note(id)), frames, library)
        try pdf.write(to: URL(fileURLWithPath: root).appendingPathComponent("out-\(Int(Date().timeIntervalSince1970)).pdf"))
    }

    /// Works through a real recording with the models on this Mac, without any service. Needs
    /// TEST_RUNNER_OMNI_MODELS (their folder; what is missing is downloaded), TEST_RUNNER_OMNI_MEDIA (the recording)
    /// and TEST_RUNNER_OMNI_OUT (a folder for the results). TEST_RUNNER_OMNI_MEMORY stands in for another Mac,
    /// TEST_RUNNER_OMNI_MODE=transcriptOnly leaves out the notes.
    func testOnThisMac() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["OMNI_MODELS"], let media = env["OMNI_MEDIA"], let out = env["OMNI_OUT"] else { throw XCTSkip("no models given") }
        // TEST_RUNNER_OMNI_REDO=1 keeps the subtitles of an earlier run in the same folder and only writes the notes again.
        let output = URL(fileURLWithPath: out), library = try Library(root: output.appendingPathComponent("library")), suite = "omni-live-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, testKey: "")
        Job.allCases.forEach { settings.choose(.here, for: $0) }
        settings.noteLanguage = env["OMNI_LANGUAGE"] ?? "zh"
        let machine = env["OMNI_MEMORY"].flatMap(Int.init).map { Machine(chip: "test", memory: $0) } ?? .current
        let models = ModelStore(root: URL(fileURLWithPath: folder), machine: machine)
        let mode = ProcessingMode(rawValue: env["OMNI_MODE"] ?? "") ?? .both, packs: [ModelPack] = mode == .transcriptOnly ? [.speech] : [.speech, .writing]
        var clock = Date()
        func lap(_ what: String) { print("TIME", what, String(format: "%.1f", Date().timeIntervalSince(clock))); clock = Date() }
        for pack in packs {
            models.download(pack)
            while models.states[pack]?.isBusy == true { try await Task.sleep(for: .milliseconds(200)) }
            XCTAssertEqual(models.states[pack], .ready)
        }
        lap("models")
        let processor = Processor(library: library, settings: settings, models: models)
        processor.notifies = false
        var item = MediaItem(title: URL(fileURLWithPath: media).deletingPathExtension().lastPathComponent, path: media)
        item.mode = mode
        if env["OMNI_REDO"] == "1", let old = library.items.first {
            item = old
            processor.redo(.notes, item.id)
        } else {
            library.insert(item)
            processor.enqueue([item.id])
        }
        var stage = ""
        while [.queued, .working].contains(library.item(item.id)!.status) {
            if let now = processor.activity?.stage, now != stage { lap(stage); stage = now }
            try await Task.sleep(for: .milliseconds(200))
        }
        lap(stage)
        XCTAssertEqual(library.item(item.id)?.status, .ready, library.item(item.id)?.error ?? "")
        let lines = try library.db.lines(item.id)
        try lines.map { String(format: "%.1f|%.1f|", $0.start, $0.end) + "\($0.speaker)|\($0.text)" }.joined(separator: "\n").write(to: output.appendingPathComponent("lines.txt"), atomically: true, encoding: .utf8)
        if let note = try library.db.note(item.id) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(note).write(to: output.appendingPathComponent("note.json"))
            let frames = Dictionary(uniqueKeysWithValues: try library.db.frames(item.id).map { ($0.id, $0) })
            try Exporter.pdf(library.item(item.id)!, note, frames, library).write(to: output.appendingPathComponent("notes.pdf"))
        }
        await WritingEngine.shared.stop()
    }

    /// Only the marks, on a copy of a library (TEST_RUNNER_OMNI_MARKS), with the service chosen for notes. This costs a little.
    /// The key stays where it is: the app reads it as always, and macOS asks the user first.
    func testMarksOnACopy() async throws {
        guard let root = ProcessInfo.processInfo.environment["OMNI_MARKS"] else { throw XCTSkip("no library given") }
        let library = try Library(root: URL(fileURLWithPath: root)), settings = AppSettings()
        guard settings.apiKey != nil else { return XCTFail("no access to the key") }
        let processor = Processor(library: library, settings: settings), ai = try XCTUnwrap(processor.ai(.notes)), id = library.items[0].id
        print("MODEL", ai.model)
        var draft = NoteDraft(), checkpoint = Checkpoint(), note = try XCTUnwrap(library.db.note(id))
        for n in note.sections.indices { note.sections[n].marks = nil }
        draft.note = note
        try await processor.markStills(id, &draft, checkpoint: &checkpoint, ai: ai)
        try library.db.save(draft.note, for: id)
    }

    /// Checks the engine on this Mac the way a custom service is checked, and asks it something.
    func testTheModelOnThisMacAnswers() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["OMNI_MODELS"], env["OMNI_MEDIA"] == nil, let model = Machine(chip: "", memory: env["OMNI_MEMORY"].flatMap(Int.init) ?? 16).writer else { throw XCTSkip("no models given") }
        let place = URL(fileURLWithPath: folder).appendingPathComponent(model.rawValue)
        let endpoint = try await WritingEngine.shared.start(model, in: place)
        var request = URLRequest(url: endpoint.base.appendingPathComponent("models"))
        request.setValue("Bearer wrong", forHTTPHeaderField: "Authorization")
        request.url = endpoint.base.appendingPathComponent("chat/completions")
        request.httpMethod = "POST"
        let (_, refusal) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((refusal as? HTTPURLResponse)?.statusCode, 401, "other programs cannot use it")
        let abilities = try await ChatClient.probe(endpoint, model: "any", transport: AITransport(provider: "test"))
        XCTAssertEqual(abilities.form, .schema)
        XCTAssertTrue(abilities.seesPictures)
        let answer = try await ChatClient.onThisMac(model, in: place).generate(model: model.rawValue, system: Prompts.chat(context: "### RECORDING\nTRANSCRIPT\n[1:05] Ann: The oven has to be at 230 degrees.", multiple: false),
                                                                               messages: [ChatMessage(fromUser: true, text: "烤箱要多少度？")])
        print("ANSWER", answer)
        XCTAssertTrue(answer.contains("230") && answer.contains("1:05"), answer)
        await WritingEngine.shared.stop()
        try await Task.sleep(for: .seconds(2))
        do { _ = try await URLSession.shared.data(from: endpoint.base); XCTFail("still running") } catch {}
    }

    /// Uses a llama-server that is running at its former usual address the way a user would: found, chosen, asked.
    /// Needs TEST_RUNNER_OMNI_LLAMA=1.
    func testAProgramOnThisMacIsFoundAndUsed() async throws {
        guard ProcessInfo.processInfo.environment["OMNI_LLAMA"] != nil else { throw XCTSkip("not asked for") }
        let suite = "omni-live-\(UUID().uuidString)", root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, testKey: "")
        let processor = Processor(library: try Library(root: root), settings: settings), connections = processor.connections
        await connections.look()
        let service = try XCTUnwrap(connections.listed.first { $0.name == "llama.cpp" }), model = try XCTUnwrap(connections.models(service).first)
        print("FOUND", model)
        XCTAssertEqual(model.abilities?.seesPictures, true)
        for job in [Job.notes, .questions] { connections.choose(ModelChoice(source: service.id, model: model.id), for: job) }
        let ai = try XCTUnwrap(processor.ai(.notes)), picture = try XCTUnwrap(ChatClient.picture(of: "4827"))
        let schema: [String: Any] = ["type": "array", "items": ["type": "object", "properties": ["name": ["type": "string"], "number": ["type": "integer"]], "required": ["name", "number"]]]
        let answer = try await ai.client.runJob(model: ai.model, parts: [.text("List every picture with its name and the number it shows."), .text("F1"), .image(picture, .high)], schema: schema)
        print("ANSWER", answer)
        XCTAssertTrue(answer.contains("4827") && answer.contains("F1"), answer)
        let chat = try XCTUnwrap(processor.ai(.questions))
        let reply = try await chat.client.generate(model: chat.model, system: "The oven has to be at 230 degrees.", messages: [ChatMessage(fromUser: true, text: "烤箱要多少度？")])
        XCTAssertTrue(reply.contains("230"), reply)
    }

    /// Works through a recording with a program that is running on this Mac: subtitles, translation, notes, a question.
    /// Needs TEST_RUNNER_OMNI_SERVICE (its name), TEST_RUNNER_OMNI_MODEL, TEST_RUNNER_OMNI_MEDIA, TEST_RUNNER_OMNI_OUT;
    /// TEST_RUNNER_OMNI_HEARS is a model of it for the subtitles, otherwise the ones of this Mac make them, which are in
    /// TEST_RUNNER_OMNI_MODELS.
    func testWithAProgram() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let name = env["OMNI_SERVICE"], let wanted = env["OMNI_MODEL"], let media = env["OMNI_MEDIA"], let out = env["OMNI_OUT"], let folder = env["OMNI_MODELS"] else { throw XCTSkip("not asked for") }
        let output = URL(fileURLWithPath: out), library = try Library(root: output.appendingPathComponent("library")), suite = "omni-live-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, testKey: "")
        settings.noteLanguage = "zh"
        settings.translatesSubtitles = true
        let models = ModelStore(root: URL(fileURLWithPath: folder)), processor = Processor(library: library, settings: settings, models: models), connections = processor.connections
        processor.notifies = false
        await connections.look()
        let service = try XCTUnwrap(connections.listed.first { $0.name == name }), all = connections.models(service)
        all.forEach { print("MODEL", $0) }
        func choice(_ part: String) throws -> ModelChoice { ModelChoice(source: service.id, model: try XCTUnwrap(all.first { $0.id.contains(part) }).id) }
        for job in Job.allCases where job != .subtitles { connections.choose(try choice(wanted), for: job) }
        if let hears = env["OMNI_HEARS"] { connections.choose(try choice(hears), for: .subtitles) } else { settings.choose(.here, for: .subtitles) }
        for job in Job.allCases where settings.choice(job).source != ModelChoice.mac { XCTAssertNil(connections.obstacle(job, settings.choice(job)), "\(job)") }
        var item = MediaItem(title: URL(fileURLWithPath: media).deletingPathExtension().lastPathComponent, path: media)
        item.mode = .both
        // What an earlier run that was cut short has left is finished.
        if let old = library.items.first { item = old } else { library.insert(item) }
        processor.enqueue([item.id])
        var stage = "", clock = Date()
        func lap() { print("TIME", stage, String(format: "%.1f", Date().timeIntervalSince(clock))); clock = Date() }
        while [.queued, .working].contains(library.item(item.id)!.status) {
            if let now = processor.activity?.stage, now != stage { lap(); stage = now }
            try await Task.sleep(for: .milliseconds(200))
        }
        lap()
        XCTAssertEqual(library.item(item.id)?.status, .ready, library.item(item.id)?.error ?? "")
        let lines = try library.db.lines(item.id)
        lines.prefix(12).forEach { print("LINE", $0) }
        print("LINES", lines.count)
        let note = try XCTUnwrap(library.db.note(item.id)), encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(note).write(to: output.appendingPathComponent("note.json"))
        let frames = Dictionary(uniqueKeysWithValues: try library.db.frames(item.id).map { ($0.id, $0) })
        try Exporter.pdf(library.item(item.id)!, note, frames, library).write(to: output.appendingPathComponent("notes.pdf"))
        stage = "question"; clock = Date()
        let ai = try XCTUnwrap(processor.ai(.questions)), text = lines.map { "[\(Int($0.start) / 60):\(String(format: "%02d", Int($0.start) % 60))] \($0.text)" }.joined(separator: "\n")
        print("ANSWER", try await ai.client.generate(model: ai.model, system: Prompts.chat(context: "### RECORDING\nTRANSCRIPT\n" + text, multiple: false),
                                                     messages: [ChatMessage(fromUser: true, text: "这段视频讲了什么？用两句话回答，带上时间。")]))
        lap()
    }

    /// How exactly words that were written down elsewhere are timed. Needs TEST_RUNNER_OMNI_MODELS and
    /// TEST_RUNNER_OMNI_SAID, a folder with said.wav and said.json: [{"text", "start", "end"}].
    func testTimesOfWordsWrittenElsewhere() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["OMNI_MODELS"], let said = env["OMNI_SAID"] else { throw XCTSkip("not asked for") }
        struct Sentence: Decodable { var text: String; var start: Double; var end: Double }
        let place = URL(fileURLWithPath: said), truth = try JSONDecoder().decode([Sentence].self, from: Data(contentsOf: place.appendingPathComponent("said.json")))
        let url = place.appendingPathComponent("said.wav"), info = try await MediaTools.probe(url)
        let loaded = try await MediaTools.sound(from: url, start: 0, length: 1200, duration: info.duration), sound = try XCTUnwrap(loaded)
        let models = URL(fileURLWithPath: folder), folders = SpeechEngine.Folders(speech: models.appendingPathComponent("speech"), speakers: models.appendingPathComponent("speakers"))
        let heard = try await SpeechEngine.shared.words(sound.samples, language: nil, prefersTraditional: false, in: folders) { _ in }.words
        await SpeechEngine.shared.unload()
        let text = truth.map(\.text).joined(separator: " "), voiced = MediaTools.voicedFrames(sound.samples[...])
        for (name, words) in [("pauses", Subtitles.timed(text, voiced: voiced, offset: 0)), ("matched", Subtitles.timed(text, voiced: voiced, offset: 0, heard: heard))] {
            var rest = words[...], off: [Double] = []
            for sentence in truth {
                let count = sentence.text.filter { !$0.isWhitespace }.count
                var taken: [SpokenWord] = []
                while taken.map({ $0.text.filter { !$0.isWhitespace }.count }).reduce(0, +) < count, let word = rest.popFirst() { taken.append(word) }
                off += [abs(taken.first!.start - sentence.start), abs(taken.last!.end - sentence.end)]
            }
            print("TIMES", name, "average", String(format: "%.2f", off.reduce(0, +) / Double(off.count)), "worst", String(format: "%.2f", off.max()!))
            if name == "matched" { XCTAssertLessThan(off.reduce(0, +) / Double(off.count), 0.35) }
        }
    }
}
