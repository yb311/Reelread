import AppKit
import AVFoundation
import NaturalLanguage
import Observation
import UserNotifications

/// How closely the AI looks at a part of a video.
struct WatchPlan {
    /// Pictures a second. Nil leaves it to the model, for videos too long to be looked at evenly.
    let fps: Double?
    let hasSound: Bool
    /// About how much the video adds to the request: 70 tokens a picture and 25 a second of sound.
    /// For long videos this is the upper end.
    let tokens: Int

    init(_ range: ClosedRange<Double>, hasSpeech: Bool) {
        let length = range.upperBound - range.lowerBound
        // Movement needs more than one picture a second, which short parts can afford.
        fps = length <= 120 ? 4 : length <= 600 ? 2 : length <= 3600 ? 1 : nil
        // The transcript already says what the sound does.
        hasSound = !hasSpeech
        tokens = Int(length * ((fps ?? 1) * 70 + (hasSpeech ? 0 : 25)))
    }

    var clipRate: Double { fps.map { max($0, 2) } ?? 4 }
}

/// How a long recording is divided. In one piece, hours of material would leave little room for
/// each topic, and beyond a certain length Gemini accepts neither the sound nor the video.
enum PartPlan {
    static let length = 3600.0

    static func isLong(_ duration: Double, length: Double = length) -> Bool { duration > length * 1.5 }

    static func count(from start: Double, to end: Double, length: Double = length) -> Int {
        isLong(end - start, length: length) ? Int(((end - start) / length).rounded()) : 1
    }

    /// Where the part that begins at `start` ends: at the longest pause near the target.
    static func end(from start: Double, to end: Double, length: Double = length, lines: [TranscriptLine]) -> Double {
        let parts = count(from: start, to: end, length: length)
        guard parts > 1 else { return end }
        let target = start + (end - start) / Double(parts)
        var best = (time: target, pause: 0.0)
        for (line, next) in zip(lines, lines.dropFirst()) where abs(next.start - target) < 180 && next.start - line.end > best.pause {
            best = (next.start, next.start - line.end)
        }
        return best.time
    }
}

/// Works through the queue one file at a time. Every finished step is saved, so stopping or
/// quitting never repeats work that is already done.
@MainActor @Observable
final class Processor {
    struct Activity: Equatable {
        var itemID: String
        var stage: String
        var fraction: Double
    }

    private(set) var activity: Activity?
    private(set) var isPaused: Bool

    @ObservationIgnored private let library: Library
    @ObservationIgnored private let settings: AppSettings
    let models: ModelStore
    /// What is there to choose from.
    var connections: Connections { found! }
    @ObservationIgnored private var found: Connections?
    @ObservationIgnored private let makeClient: (String) -> GeminiClient
    /// How the other services are reached. Replaced in tests.
    @ObservationIgnored var web = AITransport(provider: "")
    @ObservationIgnored var openAIBase: URL?
    @ObservationIgnored var speech: any SpeechRecognizer = SpeechEngine.shared
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored var notifies = true
    /// Items worked on without being asked, which are not worth a notification.
    @ObservationIgnored private var quiet: Set<String> = []

    private static let chunkLength = 20.0 * 60

    init(library: Library, settings: AppSettings, models: ModelStore? = nil, makeClient: @escaping (String) -> GeminiClient = { GeminiClient(key: $0) }) {
        self.library = library
        self.settings = settings
        self.models = models ?? ModelStore(root: library.root.appendingPathComponent("models", isDirectory: true))
        self.makeClient = makeClient
        isPaused = UserDefaults.standard.bool(forKey: "queuePaused")
        for item in library.items where item.status == .working { library.update(item.id) { $0.status = .queued } }
        found = Connections(settings: settings) { [weak self] name, isLocal in self?.transport(name, isLocal: isLocal) ?? AITransport(provider: name, isLocal: isLocal) }
        found?.changed = { [weak self] in self?.setupChanged() }
        self.models.changed = { [weak self] in self?.setupChanged() }
    }

    // MARK: Who does what

    func checkKey(_ key: String, of owner: AppSettings.KeyOwner = .gemini) async throws {
        switch owner {
        case .gemini: try await makeClient(key).checkKey()
        case .openAI: try await openAI(key).checkKey()
        case .service: break
        }
    }

    func transport(_ provider: String, isLocal: Bool = false) -> AITransport {
        var transport = web
        (transport.provider, transport.isLocal) = (provider, isLocal)
        return transport
    }

    private func openAI(_ key: String) -> OpenAIClient {
        var client = OpenAIClient(key: key, transport: transport("OpenAI"))
        if let openAIBase { client.base = openAIBase }
        return client
    }

    /// The only one that hears and watches.
    var gemini: GeminiClient? { settings.apiKey.map(makeClient) }

    /// Nil until whoever was chosen for the job can do it.
    func ai(_ job: Job) -> AI? {
        let choice = settings.choice(job)
        switch choice.source {
        case ModelChoice.gemini: return gemini.map { AI(client: $0, model: choice.model) }
        case ModelChoice.openAI: return settings.openAIKey.map { AI(client: openAI($0), model: choice.model) }
        case ModelChoice.mac:
            guard models.isReady(.writing), let model = models.machine.writer else { return nil }
            return AI(client: ChatClient.onThisMac(model, in: models.folder(model)), model: model.rawValue)
        default:
            guard let service = settings.service(choice.source), let abilities = settings.abilities(choice), connections.obstacle(job, choice) == nil else { return nil }
            return client(service, choice.model, abilities).map { AI(client: $0, model: choice.model) }
        }
    }

    private func client(_ service: Service, _ model: String, _ abilities: ServiceAbilities) -> ChatClient? {
        guard let base = service.url, let root = service.root else { return nil }
        let key = settings.key(.service(service.id)) ?? "", isLocal = service.isLocal && abilities.isRemote != true
        let endpoint = ChatClient.Endpoint(base: base, key: key), transport = transport(service.name, isLocal: service.isLocal)
        var client = ChatClient(limits: isLocal ? .local(context: abilities.context ?? ServiceAbilities.localContext) : .custom, abilities: abilities, endpoint: { endpoint }, transport: transport)
        switch service.kind {
        case .ollama: client.format = .ollama
        case .lmStudio:
            let context = abilities.context ?? ServiceAbilities.localContext
            client.endpoint = {
                var endpoint = endpoint
                endpoint.model = try await LMStudioLoader.shared.start(model, context: context, at: root, key: key, transport: transport)
                return endpoint
            }
            if abilities.thinks == true { client.extras = { ["reasoning_effort": "none"] } }
            client.finished = { await LMStudioLoader.shared.finished(model, at: root, transport: transport) }
        case .llama: client.extras = { ["chat_template_kwargs": ["enable_thinking": false], "cache_prompt": true] }
        case .other: break
        }
        client.limits.needsBounds = isLocal && service.kind != .other
        client.isFree = isLocal
        return client
    }

    /// Who makes subtitles: the one chosen, or else this Mac if it can.
    var transcriber: ModelChoice? {
        let choice = settings.choice(.subtitles), hasLocal = models.isReady(.speech)
        let isReady = switch choice.source {
        case ModelChoice.gemini: settings.apiKey != nil
        case ModelChoice.openAI: settings.openAIKey != nil
        case ModelChoice.mac: hasLocal
        default: settings.service(choice.source) != nil && connections.obstacle(.subtitles, choice) == nil
        }
        return isReady ? choice : hasLocal ? .here : nil
    }

    private func listener(_ choice: ModelChoice) -> SpeechClient? {
        if choice.source == ModelChoice.openAI {
            return settings.openAIKey.map { SpeechClient(model: choice.model, base: (openAIBase ?? URL(string: "https://api.openai.com")!).appendingPathComponent("v1"), key: $0, transport: transport("OpenAI"), takesHints: true) }
        }
        guard let service = settings.service(choice.source), let base = service.url else { return nil }
        return SpeechClient(model: choice.model, base: base, key: settings.key(.service(service.id)) ?? "", transport: transport(service.name, isLocal: service.isLocal), atOnce: service.isLocal ? 1 : 6)
    }

    /// Who gets paid for a job, nil where it costs nothing.
    private func paid(_ choice: ModelChoice?) -> Usage? {
        guard let choice else { return nil }
        switch choice.source {
        case ModelChoice.gemini: return Usage(provider: "Gemini", model: choice.model)
        case ModelChoice.openAI: return Usage(provider: "OpenAI", model: choice.model)
        case ModelChoice.mac: return nil
        default:
            guard let service = settings.service(choice.source), !service.isLocal || settings.abilities(choice)?.isRemote == true else { return nil }
            return Usage(provider: service.name, model: choice.model)
        }
    }

    func estimate(_ duration: Double, hasVideo: Bool, mode: ProcessingMode, watches: Bool) -> CostEstimate {
        .processing(duration, hasVideo: hasVideo, mode: mode, watches: watches, subtitles: paid(transcriber), notes: paid(settings.choice(.notes)), watching: settings.watchingModel.rawValue)
    }

    /// Everything a normal video needs can be done.
    var isSetUp: Bool { ai(.notes) != nil && transcriber != nil }

    var queued: [MediaItem] { library.items.filter { $0.status == .queued }.sorted { $0.addedAt < $1.addedAt } }

    // MARK: Queue

    func kick() {
        guard task == nil, !isPaused, let next = queued.first else { return }
        library.update(next.id) { $0.status = .working; $0.error = nil }
        activity = Activity(itemID: next.id, stage: L("准备中"), fraction: 0)
        task = Task {
            // Keeps the Mac awake and the app out of App Nap while it works.
            let token = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Processing media")
            await Meter.$current.withValue(Meter(item: next.id, db: library.db)) { await run(next.id) }
            ProcessInfo.processInfo.endActivity(token)
            activity = nil
            task = nil
            kick()
        }
    }

    /// Finishes nothing new; the current file goes back to the front of the queue.
    func setPaused(_ paused: Bool) {
        isPaused = paused
        UserDefaults.standard.set(paused, forKey: "queuePaused")
        if paused { task?.cancel() } else { kick() }
    }

    func stop(_ ids: Set<String>) {
        for id in ids {
            guard let item = library.item(id), item.status == .queued || item.status == .working else { continue }
            abandonJob(id)
            // What was there before is still complete.
            library.update(id) { $0.status = forgetWatching(id) ? .ready : .stopped }
            if activity?.itemID == id { task?.cancel() }
        }
    }

    func stopAll() { stop(Set(library.items.filter { $0.status == .queued || $0.status == .working }.map(\.id))) }

    private func abandonJob(_ id: String) {
        guard var checkpoint = try? library.db.checkpoint(id), let job = checkpoint.pendingJob else { return }
        let file = checkpoint.uploadedFile, clients: [any AIClient] = [gemini, settings.openAIKey.map(openAI)].compactMap { $0 }
        checkpoint.pendingJob = nil
        checkpoint.uploadedFile = nil
        library.attempt { try library.db.save(checkpoint, for: id) }
        Task {
            RunningJobs.shared.stop(job)
            await clients.first { $0.owns(job) }?.cancelJob(job)
            if let file { await gemini?.deleteFile(file) }
        }
    }

    /// Continues from the last finished step.
    func enqueue(_ ids: Set<String>) {
        for id in ids where library.item(id)?.hasMedia == true && activity?.itemID != id {
            library.update(id) { $0.status = .queued; $0.error = nil }
        }
        kick()
    }

    /// Continues everything that was waiting for a key or a model.
    func setupChanged() {
        guard ai(.notes) != nil || transcriber != nil else { return }
        enqueue(Set(library.items.filter { $0.status == .needsKey }.map(\.id)))
    }

    enum Redo { case transcript, notes, screenText, translation, everything }

    func redo(_ what: Redo, _ id: String, kind: ContentKind? = nil) {
        guard activity?.itemID != id, let old = try? library.db.checkpoint(id) else { return }
        var checkpoint = Checkpoint(framesDone: old.framesDone, textDone: old.textDone)
        switch what {
        case .transcript: checkpoint.notesDone = true
        case .notes:
            checkpoint.transcriptDone = true
            checkpoint.translationDone = old.translationDone
        case .screenText, .translation:
            (checkpoint.transcriptDone, checkpoint.notesDone) = (true, true)
            if what == .screenText {
                checkpoint.textDone = nil
                checkpoint.translationDone = true
            } else {
                checkpoint.wantsTranslation = true
                // Clearing what is there makes the step start from the beginning.
                library.attempt { try library.db.clearTranslations(id) }
                library.touch(id)
            }
        case .everything: (checkpoint.framesDone, checkpoint.textDone) = (false, nil)
        }
        if what == .notes || what == .everything, settings.watchesVideos, library.item(id)?.hasVideo == true { checkpoint.watch = .whole }
        library.attempt {
            try library.db.save(checkpoint, for: id)
            if checkpoint.textDone != true, what == .screenText || what == .everything { try library.db.setTextProgress(0, for: id) }
        }
        library.update(id) {
            if let kind { $0.kind = kind; $0.kindIsManual = true }
            // Asking for something that was left out at import adds it.
            if what == .transcript, $0.mode == .notesOnly { $0.mode = .both }
            if what == .notes, $0.mode == .transcriptOnly { $0.mode = .both }
        }
        enqueue([id])
    }

    /// Lets the AI watch the video itself, or a part of it.
    func watch(_ id: String, _ range: ClosedRange<Double>, isWhole: Bool) {
        guard activity?.itemID != id, let old = try? library.db.checkpoint(id) else { return }
        library.attempt {
            try library.db.save(Checkpoint(framesDone: old.framesDone, transcriptDone: true, notesDone: !isWhole, textDone: old.textDone, translationDone: true,
                                           watch: Watch(start: range.lowerBound, end: range.upperBound, isWhole: isWhole)), for: id)
        }
        if isWhole { library.update(id) { if $0.mode == .transcriptOnly { $0.mode = .both } } }
        enqueue([id])
    }

    // MARK: Steps

    private func report(_ id: String, _ stage: String, _ fraction: Double) {
        guard activity?.itemID == id else { return }
        activity = Activity(itemID: id, stage: stage, fraction: min(max(fraction, 0), 1))
    }

    private func run(_ id: String) async {
        do {
            try await process(id)
            try Task.checkCancellation()
            library.update(id) { $0.status = .ready; $0.error = nil }
            notify(id, success: true)
        } catch is NeedsKey {
            library.update(id) { $0.status = .needsKey }
        } catch {
            if Task.isCancelled || error is CancellationError {
                // Paused: back in the queue. Stopped or removed: leave it as is.
                library.update(id) { if $0.status == .working { $0.status = .queued } }
            } else if forgetWatching(id) {
                library.update(id) { $0.status = .ready; $0.error = nil }
                library.problem = L("深度看视频没有完成：%@", error.localizedDescription)
            } else {
                library.update(id) { $0.status = .failed; $0.error = error.localizedDescription }
                notify(id, success: false)
            }
        }
        library.touch(id)
    }

    private struct NeedsKey: Error {}

    /// Watching is an extra: when it is given up, the video goes back to how it was.
    private func forgetWatching(_ id: String) -> Bool {
        guard var checkpoint = try? library.db.checkpoint(id), let watch = checkpoint.watch, watch.isDefault != true else { return false }
        checkpoint.watch = nil
        checkpoint.draft = nil
        checkpoint.stills = nil
        checkpoint.pendingJob = nil
        checkpoint.uploadedFile = nil
        checkpoint.notesDone = true
        library.attempt { try library.db.save(checkpoint, for: id) }
        return true
    }

    private func process(_ id: String) async throws {
        guard let item = library.item(id) else { throw CancellationError() }
        guard let original = library.originalURL(item) else { throw MediaError.missing }
        let db = library.db
        var checkpoint = try db.checkpoint(id)

        report(id, L("读取文件"), 0.01)
        let (url, info) = try await playable(original, id: id)
        library.update(id) { $0.duration = info.duration; $0.hasVideo = info.hasVideo }

        if !info.hasVideo { checkpoint.framesDone = true }
        if !info.hasVideo { checkpoint.watch = nil }
        // Only Gemini can watch. Where it was not asked for in particular, the notes do without.
        if checkpoint.watch?.isDefault == true, gemini == nil { checkpoint.watch = nil }
        if !info.hasAudio { checkpoint.transcriptDone = true }
        let mode = library.item(id)?.mode ?? .both
        let needsNotes = mode.wantsNotes && !checkpoint.notesDone
        let writer = checkpoint.watch == nil ? ai(.notes) : gemini.map { AI(client: $0, model: settings.watchingModel.rawValue) }
        // Others than Gemini cannot listen, so their notes need the transcript too.
        let needsWords = needsNotes && writer != nil && !(writer?.client is GeminiClient)
        let needsTranscript = (mode.wantsTranscript || needsWords) && !checkpoint.transcriptDone
        let transcriber = self.transcriber
        let needsWatch = checkpoint.watch?.isWhole == false

        // Reading the text is done on this Mac, so it runs beside the transcription, and also
        // when there is no key.
        let reading = info.hasVideo && checkpoint.textDone != true
            ? Task { try await readText(id, url: url, duration: info.duration, reports: !needsTranscript || transcriber == nil, keepsSamples: !checkpoint.framesDone) } : nil
        func finishReading() async throws {
            guard let reading else { return }
            try await withTaskCancellationHandler { try await reading.value } onCancel: { reading.cancel() }
            checkpoint.textDone = true
            try db.save(checkpoint, for: id)
        }
        /// Stills are picked last, when it is known what is written in the picture and what is said.
        func pickStills(isFinal: Bool = true) async throws {
            guard !checkpoint.framesDone else { return }
            report(id, L("挑选关键画面"), 0.66)
            let directory = library.framesDirectory(id)
            let frames = try await MediaTools.extractFrames(from: url, duration: info.duration, itemID: id, screen: db.screen(id), speech: db.lines(id),
                                                            samples: MediaTools.keptSamples(in: directory), to: directory) { value in
                Task { @MainActor in self.report(id, L("挑选关键画面"), 0.66 + 0.09 * value) }
            }
            try Task.checkCancellation()
            try db.replaceFrames(frames, for: id)
            library.update(id) { $0.coverFrame = frames.dropFirst(frames.count / 4).first?.file ?? frames.first?.file }
            checkpoint.framesDone = isFinal
            try db.save(checkpoint, for: id)
            if isFinal { MediaTools.forgetSamples(in: directory) }
            library.touch(id)
        }
        if needsTranscript, transcriber == nil {
            try await finishReading()
            // Picked again once there is a transcript to go by.
            try await pickStills(isFinal: false)
            throw NeedsKey()
        }

        do {
            if needsTranscript {
                if let transcriber, transcriber.source == ModelChoice.gemini, let gemini {
                    try await transcribe(id, url: url, duration: info.duration, checkpoint: &checkpoint, client: gemini, model: transcriber.model)
                } else if let transcriber, let listener = listener(transcriber) {
                    try await transcribe(id, url: url, duration: info.duration, checkpoint: &checkpoint, by: listener)
                } else { try await transcribeHere(id, url: url, duration: info.duration, checkpoint: &checkpoint) }
            }
        } catch {
            if Task.isCancelled { reading?.cancel() } else { try? await finishReading(); try? await pickStills(isFinal: false) }
            throw error
        }
        try await finishReading()
        try await pickStills()
        if needsNotes {
            guard let writer else { throw NeedsKey() }
            try await writeNotes(id, url: url, info: info, checkpoint: &checkpoint, ai: writer)
        }
        if needsWatch, let watch = checkpoint.watch {
            guard let client = gemini else { throw NeedsKey() }
            try await self.watch(watch, id, url: url, checkpoint: &checkpoint, client: client)
        }
        if try needsTranslation(id, checkpoint, mode) {
            guard let ai = ai(.translation) else { throw NeedsKey() }
            try await translate(id, required: checkpoint.wantsTranslation == true, ai: ai)
            checkpoint.wantsTranslation = nil
            checkpoint.translationDone = true
            try db.save(checkpoint, for: id)
        }
    }

    /// Finds all text in the picture. A video that cannot be read this way still gets its notes.
    private func readText(_ id: String, url: URL, duration: Double, reports: Bool, keepsSamples: Bool) async throws {
        let stage = L("识别画面文字")
        if reports { report(id, stage, 0.03) }
        do {
            let db = library.db
            try await ScreenReader.read(url, duration: duration, from: db.textProgress(id)) { value in
                if reports { Task { @MainActor in self.report(id, stage, 0.03 + 0.62 * value) } }
            } save: { lines, range, looks in
                if keepsSamples { try? MediaTools.keep(looks, from: range.lowerBound, in: library.framesDirectory(id)) }
                // Every part is kept, so that hours of reading are not lost to a pause.
                let isLast = range.upperBound >= duration
                try db.addScreen(lines, from: range.lowerBound, progress: isLast ? 0 : range.upperBound, for: id)
                self.library.touch(id)
            }
        } catch { try Task.checkCancellation() }
    }

    /// Videos added before all text was read are caught up on. This costs nothing.
    func readMissingText() {
        for item in library.items where item.status == .ready && item.hasVideo && item.hasMedia && library.originalURL(item) != nil {
            guard var checkpoint = try? library.db.checkpoint(item.id), checkpoint.framesDone, checkpoint.textDone != true else { continue }
            // Nothing that would be sent to the AI may start by itself.
            (checkpoint.transcriptDone, checkpoint.notesDone, checkpoint.translationDone) = (true, true, true)
            library.attempt { try library.db.save(checkpoint, for: item.id) }
            quiet.insert(item.id)
            library.update(item.id) { $0.status = .queued }
        }
        kick()
    }

    /// Runs `work` on a few batches at a time. A batch that keeps failing is skipped, unless the
    /// whole step was `required`.
    private func inBatches<T: Sendable>(_ all: [T], of size: Int, required: Bool, work: @escaping @MainActor ([T]) async throws -> Void,
                                        progress: (Double) -> Void) async throws {
        let batches = stride(from: 0, to: all.count, by: size).map { Array(all[$0..<min($0 + size, all.count)]) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            func start(_ batch: [T]) {
                group.addTask { @MainActor in
                    for attempt in 1... {
                        do { return try await work(batch) } catch let error as AIError where error.isRetryable {
                            if attempt == 3 { if required { throw error } else { return } }
                        }
                    }
                }
            }
            for batch in batches.prefix(3) { start(batch) }
            var next = 3, done = 0
            while try await group.next() != nil {
                done += 1
                progress(Double(done) / Double(batches.count))
                if next < batches.count { start(batches[next]); next += 1 }
            }
        }
        try Task.checkCancellation()
    }

    // MARK: Translating

    private func needsTranslation(_ id: String, _ checkpoint: Checkpoint, _ mode: ProcessingMode) throws -> Bool {
        if checkpoint.wantsTranslation == true { return true }
        guard mode.wantsTranscript, settings.translatesSubtitles, checkpoint.translationDone != true else { return false }
        let lines = try library.db.lines(id)
        guard !lines.isEmpty else { return false }
        return !Self.isWritten(lines.map(\.text).joined(separator: " "), in: settings.subtitleLanguageCode)
    }

    /// Whether the text is already in the language, going by most of it.
    nonisolated static func isWritten(_ text: String, in code: String) -> Bool {
        guard let found = NLLanguageRecognizer.dominantLanguage(for: String(text.prefix(4000)))?.rawValue else { return false }
        guard found.hasPrefix("zh") else { return found.prefix(2) == code.prefix(2) }
        let traditional = code.contains("Hant") || code.contains("TW") || code.contains("HK")
        return code.hasPrefix("zh") && found.contains("Hant") == traditional
    }

    private func translate(_ id: String, required: Bool, ai: AI) async throws {
        guard let item = library.item(id) else { throw CancellationError() }
        let db = library.db, lines = try db.lines(id)
        let waiting = lines.indices.filter { lines[$0].translation.isEmpty }
        let language = settings.subtitleLanguageName, client = ai.client, model = ai.model
        report(id, L("翻译字幕"), 0.92)
        try await inBatches(waiting, of: ai.limits.linesTranslatedAtOnce, required: required) { batch in
            let before = lines[max(0, batch[0] - 6)..<batch[0]].map(\.text)
            let raw = try await client.runJob(model: model, parts: [
                .text(Prompts.translation(title: item.title, language: language, before: before)),
                .text("LINES\n" + batch.map { "\($0 + 1): \(lines[$0].text)" }.joined(separator: "\n")),
            ], schema: Prompts.translationSchema)
            guard let texts = ModelOutput.translation(raw) else { throw AIError(kind: .badOutput) }
            let found = batch.compactMap { i in texts[i + 1].map { (lines[i].id, $0) } }
            guard !found.isEmpty else { throw AIError(kind: .badOutput) }
            try db.setTranslations(Dictionary(uniqueKeysWithValues: found), for: id)
            self.library.touch(id)
        } progress: { self.report(id, L("翻译字幕"), 0.92 + 0.08 * $0) }
    }

    private func playable(_ original: URL, id: String) async throws -> (URL, MediaTools.Info) {
        if let copy = library.convertedURL(id), let info = try? await MediaTools.probe(copy) { return (copy, info) }
        let info: MediaTools.Info?, problem: Error?
        do { (info, problem) = (try await MediaTools.probe(original), nil) } catch { (info, problem) = (nil, error) }
        if let info, await MediaTools.decodes(original, info) { return (original, info) }
        // Also covers files macOS usually plays, such as MP4 with AV1 on a Mac that cannot decode it.
        report(id, L("转换格式"), 0)
        do {
            let copy = try await MediaTools.convert(original, to: library.mediaDirectory, name: id) { value in
                Task { @MainActor in self.report(id, L("转换格式"), value) }
            }
            return (copy, try await MediaTools.probe(copy))
        } catch {
            try Task.checkCancellation()
            // At least the sound can be used.
            if let info { return (original, info) }
            if let problem, !MediaTools.extraExtensions.contains(original.pathExtension.lowercased()) { throw problem }
            throw error
        }
    }

    /// Forgets a job that belongs to a service no longer in use, or that did not survive a restart.
    private func dropLostJob(_ id: String, _ checkpoint: inout Checkpoint, _ client: any AIClient) throws {
        guard let job = checkpoint.pendingJob, !client.owns(job) else { return }
        checkpoint.pendingJob = nil
        checkpoint.pendingChunkEnd = nil
        checkpoint.uploadedFile = nil
        try library.db.save(checkpoint, for: id)
    }

    /// Makes the subtitles on this Mac.
    private func transcribeHere(_ id: String, url: URL, duration: Double, checkpoint: inout Checkpoint) async throws {
        let db = library.db, engine = speech, folders = models.speechFolders
        checkpoint.pendingJob = nil
        checkpoint.pendingChunkEnd = nil
        checkpoint.uploadedFile = nil
        defer { Task { await engine.unload() } }
        // Voices are told apart within the whole recording, so that a name stays with its voice.
        report(id, L("分辨说话人"), 0.03)
        let turns = try await self.turns(url, duration: duration, folders: folders)
        let prefersTraditional = settings.prefersTraditional
        var language: String?
        while !checkpoint.transcriptDone {
            let start = checkpoint.transcribedUntil
            func progress(_ time: Double) { report(id, L("识别字幕"), 0.08 + 0.57 * (start + time) / duration) }
            progress(0)
            guard let sound = try await MediaTools.sound(from: url, start: start, length: Self.chunkLength, duration: duration) else {
                if start == 0 { try db.replaceLines([], for: id) }
                checkpoint.transcriptDone = true
                try db.save(checkpoint, for: id)
                break
            }
            var lines: [TranscriptLine] = []
            if !sound.isSilent {
                let found = try await engine.words(sound.samples, language: language, prefersTraditional: prefersTraditional, in: folders) { part in
                    Task { @MainActor in progress(part * (sound.end - start)) }
                }
                if !found.words.isEmpty { language = found.language }
                let part = turns.filter { $0.end > start && $0.start < sound.end }.map { SpeakerTurn(speaker: $0.speaker, start: $0.start - start, end: $0.end - start) }
                lines = Subtitles.lines(found.words, turns: part, offset: start)
                if found.language == "zh" { for i in lines.indices { lines[i].text = Subtitles.chinese(lines[i].text, traditional: prefersTraditional) } }
            }
            if start > 0 { try db.append(lines, from: start, to: id) } else { try db.replaceLines(lines, for: id) }
            checkpoint.transcribedUntil = sound.end
            checkpoint.transcriptDone = sound.end >= duration - 0.3
            try db.save(checkpoint, for: id)
            library.touch(id)
        }
    }

    /// Has the words written down elsewhere, a phrase at a time.
    private func transcribe(_ id: String, url: URL, duration: Double, checkpoint: inout Checkpoint, by listener: SpeechClient) async throws {
        let db = library.db, prefersTraditional = settings.prefersTraditional
        (checkpoint.pendingJob, checkpoint.pendingChunkEnd, checkpoint.uploadedFile) = (nil, nil, nil)
        // These services say neither when something was said nor by whom. This Mac hears both, if it
        // has the models for it. Otherwise the pauses have to do.
        let engine = speech, folders = models.speechFolders, listens = models.isReady(.speech)
        defer { if listens { Task { await engine.unload() } } }
        var turns: [SpeakerTurn] = []
        if listens {
            report(id, L("分辨说话人"), 0.03)
            turns = try await self.turns(url, duration: duration, folders: folders)
        }
        var languages: [String] = [], heardLanguage: String?
        while !checkpoint.transcriptDone {
            let start = checkpoint.transcribedUntil
            report(id, L("识别字幕"), 0.08 + 0.57 * start / duration)
            guard let sound = try await MediaTools.sound(from: url, start: start, length: Self.chunkLength, duration: duration) else {
                if start == 0 { try db.replaceLines([], for: id) }
                checkpoint.transcriptDone = true
                try db.save(checkpoint, for: id)
                break
            }
            var lines: [TranscriptLine] = []
            if !sound.isSilent {
                let samples = sound.samples, phrases = await Task.detached { MediaTools.phrases(samples) }.value
                var texts = [String](repeating: "", count: phrases.count), next = 0, done = 0
                try await withThrowingTaskGroup(of: (Int, String, [String]).self) { group in
                    func startNext() {
                        guard next < phrases.count else { return }
                        let n = next, hints = languages
                        next += 1
                        group.addTask { let found = try await listener.text(samples[phrases[n]], languages: hints); return (n, found.text, found.languages) }
                    }
                    for _ in 0..<listener.atOnce { startNext() }
                    while let (n, text, found) = try await group.next() {
                        texts[n] = text
                        // Phrases are short, so it helps to know what else is spoken.
                        for language in found where !languages.contains(language) { languages.append(language) }
                        done += 1
                        report(id, L("识别字幕"), 0.08 + 0.57 * (start + Double(done) / Double(phrases.count) * (sound.end - start) * (listens ? 0.6 : 1)) / duration)
                        startNext()
                    }
                }
                try Task.checkCancellation()
                var heard: [SpokenWord] = []
                if listens {
                    let found = try await engine.words(samples, language: heardLanguage, prefersTraditional: prefersTraditional, in: folders) { part in
                        Task { @MainActor in self.report(id, L("对准时间"), 0.08 + 0.57 * (start + (0.6 + 0.4 * part) * (sound.end - start)) / duration) }
                    }
                    if !found.words.isEmpty { heardLanguage = found.language }
                    heard = found.words
                }
                let timing = heard
                let words = await Task.detached {
                    zip(phrases, texts).flatMap { phrase, text in
                        let range = Double(phrase.lowerBound) / 16000...Double(phrase.upperBound) / 16000
                        return Subtitles.timed(text, voiced: MediaTools.voicedFrames(samples[phrase]), offset: range.lowerBound, heard: timing.filter { range.contains(($0.start + $0.end) / 2) })
                    }
                }.value
                let part = turns.filter { $0.end > start && $0.start < sound.end }.map { SpeakerTurn(speaker: $0.speaker, start: $0.start - start, end: $0.end - start) }
                lines = Subtitles.lines(words, turns: part, offset: start)
                if NLLanguageRecognizer.dominantLanguage(for: String(texts.joined(separator: " ").prefix(4000)))?.rawValue.hasPrefix("zh") == true {
                    for i in lines.indices { lines[i].text = Subtitles.chinese(lines[i].text, traditional: prefersTraditional) }
                }
            }
            if start > 0 { try db.append(lines, from: start, to: id) } else { try db.replaceLines(lines, for: id) }
            checkpoint.transcribedUntil = sound.end
            checkpoint.transcriptDone = sound.end >= duration - 0.3
            try db.save(checkpoint, for: id)
            library.touch(id)
        }
    }

    /// Three hours at a time, because sound takes a lot of memory. Beyond that, voices are not
    /// recognised again but numbered on.
    private func turns(_ url: URL, duration: Double, folders: SpeechEngine.Folders) async throws -> [SpeakerTurn] {
        var all: [SpeakerTurn] = [], start = 0.0
        while let sound = try await MediaTools.sound(from: url, start: start, length: 3 * 3600, duration: duration) {
            let known = all.map(\.speaker).max() ?? 0
            if !sound.isSilent {
                // Subtitles without names are better than none.
                do { all += try await speech.turns(sound.samples, in: folders).map { SpeakerTurn(speaker: known + $0.speaker, start: start + $0.start, end: start + $0.end) } }
                catch { try Task.checkCancellation() }
            }
            start = sound.end
            if start >= duration - 0.3 { break }
        }
        return all
    }

    private func transcribe(_ id: String, url: URL, duration: Double, checkpoint: inout Checkpoint, client: GeminiClient, model: String) async throws {
        let db = library.db
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("omnivideo-\(id).m4a")
        defer { try? FileManager.default.removeItem(at: work) }
        try dropLostJob(id, &checkpoint, client)
        var failures = 0

        while !checkpoint.transcriptDone {
            let start = checkpoint.transcribedUntil
            report(id, L("识别字幕"), 0.03 + 0.62 * start / duration)
            if checkpoint.pendingJob == nil {
                guard let chunk = try await MediaTools.audioChunk(from: url, start: start, length: Self.chunkLength, duration: duration, to: work) else {
                    if start == 0 { try db.replaceLines([], for: id) }
                    checkpoint.transcriptDone = true
                    try db.save(checkpoint, for: id)
                    break
                }
                if chunk.isSilent {
                    if start == 0 { try db.replaceLines([], for: id) }
                    checkpoint.transcribedUntil = chunk.end
                    checkpoint.transcriptDone = chunk.end >= duration - 0.3
                    try db.save(checkpoint, for: id)
                    continue
                }
                let file = try await client.upload(work, mimeType: "audio/m4a")
                // The old transcript stays until the first new part has arrived.
                let done = start > 0 ? try db.lines(id) : []
                let speakers = Array(NSOrderedSet(array: done.map(\.speaker))) as? [String] ?? []
                do {
                    checkpoint.pendingJob = try await client.startJob(
                        model: model,
                        parts: [.audio(file), .text(Prompts.transcript(speakers: speakers, tail: done.suffix(3)))],
                        schema: Prompts.transcriptSchema)
                } catch {
                    Task { await client.deleteFile(file.name) }
                    throw error
                }
                checkpoint.pendingChunkEnd = chunk.end
                checkpoint.uploadedFile = file.name
                try db.save(checkpoint, for: id)
            }

            let end = checkpoint.pendingChunkEnd ?? duration
            do {
                let raw = try await wait(id, &checkpoint, client)
                guard let lines = ModelOutput.transcript(raw, offset: start, end: end) else { throw AIError(kind: .badOutput) }
                let new = Subtitles.split(Subtitles.withEndTimes(lines, duration: duration))
                if start > 0 { try db.append(new, from: start, to: id) } else { try db.replaceLines(new, for: id) }
            } catch let error as AIError where error.isRetryable && failures < 2 {
                failures += 1
                continue
            }
            failures = 0
            checkpoint.transcribedUntil = end
            checkpoint.transcriptDone = end >= duration - 0.3
            try db.save(checkpoint, for: id)
            library.touch(id)
        }
    }

    /// Writes the notes, a long recording part by part.
    private func writeNotes(_ id: String, url: URL, info: MediaTools.Info, checkpoint: inout Checkpoint, ai: AI) async throws {
        let db = library.db, watch = checkpoint.watch, client = ai.client, limits = ai.limits
        try dropLostJob(id, &checkpoint, client)
        let plan = WatchPlan(0...max(info.duration, 1), hasSpeech: try !db.lines(id).isEmpty)
        let isLong = PartPlan.isLong(info.duration, length: limits.part)
        var draft = checkpoint.draft ?? NoteDraft(), failures = 0
        if limits.writesSectionBySection { try await writeSections(id, info.duration, &draft, checkpoint: &checkpoint, ai: ai) }

        while draft.until < info.duration - 0.3 || (draft.until == 0 && draft.overviews.isEmpty) {
            guard let item = library.item(id) else { throw CancellationError() }
            let all = try db.lines(id), start = draft.until
            // A job that is already running keeps the part it was started for.
            let end = (checkpoint.pendingJob == nil ? nil : checkpoint.pendingChunkEnd) ?? PartPlan.end(from: start, to: info.duration, length: limits.part, lines: all)
            let number = draft.overviews.count + 1, count = max(number, number - 1 + PartPlan.count(from: start, to: info.duration, length: limits.part))
            let stage = watch != nil ? L("AI 正在看视频") : isLong ? L("整理笔记 %d/%d", number, count) : L("整理笔记")
            func progress(_ part: Double) { report(id, stage, (watch == nil ? 0.76 : 0.6) + (watch == nil ? 0.14 : 0.3) * (Double(number - 1) + part) / Double(count)) }
            progress(0)

            func inPart(_ time: Double) -> Bool { time >= start && (time < end || end >= info.duration) }
            let lines = all.filter { inPart($0.start) }
            if checkpoint.stills == nil {
                checkpoint.stills = try await chooseStills(id, start: start, end: end, lines: lines, ai: ai)
                try db.save(checkpoint, for: id)
                progress(0.2)
            }
            let stills = Dictionary(uniqueKeysWithValues: try db.frames(id).map { ($0.id, $0) })
            let chosen = (checkpoint.stills ?? []).compactMap { choice in stills[choice.id].map { (frame: $0, isDetailed: choice.isDetailed) } }
            // The AI only knows this part, so all times are given and read from where it begins.
            let aliases = Dictionary(uniqueKeysWithValues: chosen.enumerated().map { ("F\($0 + 1)", Frame(id: $1.frame.id, time: $1.frame.time - start, file: $1.frame.file)) })

            if checkpoint.pendingJob == nil {
                var parts: [AIPart] = []
                let gemini = client as? GeminiClient
                let listens = all.isEmpty && info.hasAudio && !item.mode.wantsTranscript && gemini != nil
                let audio: GeminiFile? = if listens, watch == nil, let gemini { try await uploadAudio(id, url: url, start: start, end: end, client: gemini) } else { nil }
                // Shown to those that can see; the others know the pictures by what is written on them.
                let shown = limits.seesPictures ? chosen : []
                let before = draft.note.sections.suffix(2).map { "\($0.title)\n\($0.plainBody)" }.joined(separator: "\n\n")
                parts.append(.text(Prompts.notes(
                    title: item.title, duration: end - start, kind: item.kindIsManual ? item.kind : draft.kind,
                    length: settings.length, language: settings.noteLanguageName, frames: shown.count, hasAudio: listens, hasVideo: watch != nil,
                    part: isLong ? (number, before) : nil)))
                if watch != nil, let gemini {
                    parts.append(try await upload(Watch(start: start, end: end, isWhole: true), plan, id, url: url, checkpoint: &checkpoint, client: gemini))
                } else if let audio {
                    parts.append(.audio(audio))
                    checkpoint.uploadedFile = audio.name
                }
                if !lines.isEmpty {
                    parts.append(.text("TRANSCRIPT\n" + lines.map { "[\(Timecode.string($0.start - start))] \($0.speaker): \($0.text)" }.joined(separator: "\n")))
                }
                let onScreen = try db.screen(id).filter { $0.end > start && $0.start < end }.listed(besides: lines, limit: limits.screen, offset: start)
                if !onScreen.isEmpty { parts.append(.text("ON SCREEN\n" + onScreen)) }
                for (n, still) in shown.enumerated() {
                    guard let image = MediaTools.thumbnail(library.frameURL(still.frame, of: id), maxPixels: still.isDetailed ? 1600 : 1280),
                          let data = MediaTools.jpeg(image, quality: still.isDetailed ? 0.8 : 0.7) else { continue }
                    parts.append(.text("F\(n + 1) at \(Timecode.string(still.frame.time - start))"))
                    parts.append(.image(data, still.isDetailed ? .ultraHigh : .high))
                }
                progress(0.3)
                if parts.count > 1 {
                    if limits.needsReminder {
                        parts.append(.text(Prompts.reminder(language: settings.noteLanguageName, sections: Prompts.sections(end - start, settings.length), frames: shown.count)))
                    }
                    checkpoint.pendingJob = try await client.startJob(model: ai.model, parts: parts, schema: Prompts.notesSchema)
                    checkpoint.pendingChunkEnd = end
                    try db.save(checkpoint, for: id)
                }
            }
            // Without a job there is nothing to be seen or heard in this part.
            if checkpoint.pendingJob != nil {
                do {
                    let raw = try await wait(id, &checkpoint, client)
                    guard let parsed = ModelOutput.note(raw, frames: aliases, duration: end - start) else { throw AIError(kind: .badOutput) }
                    let note = parsed.note.moved(by: start)
                    if draft.kind == nil { draft.kind = parsed.kind }
                    if draft.tags.isEmpty { draft.tags = parsed.tags }
                    if draft.cover == nil { draft.cover = parsed.cover.flatMap { stills[$0]?.file } }
                    draft.overviews.append(note.overview)
                    draft.note.overview = note.overview
                    draft.note.highlights += note.highlights
                    draft.note.actions += note.actions
                    draft.note.sections += note.sections
                    draft.note.diagrams = note.diagrams
                } catch let error as AIError where error.isRetryable && failures < 2 {
                    failures += 1
                    continue
                }
            }
            failures = 0
            draft.until = end
            checkpoint.draft = draft
            checkpoint.stills = nil
            try db.save(checkpoint, for: id)
            if end >= info.duration - 0.3 { break }
        }

        if limits.marksByItself, settings.marksStills { try await markStills(id, &draft, checkpoint: &checkpoint, ai: ai) }
        if draft.overviews.count > 1 || (limits.writesSectionBySection && !draft.note.sections.isEmpty) { try await combine(id, &draft, info.duration, checkpoint: &checkpoint, ai: ai) }
        if !draft.overviews.isEmpty {
            try db.save(draft.note, for: id)
            library.update(id) {
                $0.overview = draft.note.overview
                if !$0.kindIsManual, let kind = draft.kind { $0.kind = kind }
                if $0.tags.isEmpty { $0.tags = draft.tags }
                if let cover = draft.cover { $0.coverFrame = cover }
            }
        }
        checkpoint.notesDone = true
        checkpoint.watch = nil
        checkpoint.draft = nil
        checkpoint.stills = nil
        try db.save(checkpoint, for: id)
    }

    /// Points out in a few stills what the notes beside them are about. The notes are good without it,
    /// so no failure here holds them up.
    func markStills(_ id: String, _ draft: inout NoteDraft, checkpoint: inout Checkpoint, ai: AI) async throws {
        let db = library.db, language = settings.noteLanguageName, atOnce = (ai.client as? ChatClient)?.isFree == true ? 1 : 4
        let lines = try db.lines(id), screen = try db.screen(id), frames = Dictionary(try db.frames(id).map { (Placed.ref($0.id), $0) }) { a, _ in a }
        report(id, L("标注截图"), 0.895)
        if draft.toMark == nil {
            draft.toMark = (try? await Annotator.choose(in: draft.note.sections, frames: frames, directory: library.framesDirectory(id), ai: ai)) ?? []
            try Task.checkCancellation()
            checkpoint.draft = draft
            try db.save(checkpoint, for: id)
        }
        while let now = draft.toMark?.prefix(atOnce), !now.isEmpty {
            let found = await withTaskGroup(of: (String, [StillMark]).self) { group in
                for item in now {
                    guard let frame = frames[item.still] else { continue }
                    let url = library.frameURL(frame, of: id), section = draft.note.sections.first { $0.frameIDs.contains(frame.id) }
                    group.addTask {
                        (item.still, (try? await Annotator.marks(in: frame, at: url, of: section, asked: item.what, lines: lines, screen: screen, ai: ai, language: language)) ?? [])
                    }
                }
                return await group.reduce(into: []) { $0.append($1) }
            }
            try Task.checkCancellation()
            for (ref, marks) in found where !marks.isEmpty {
                guard let n = draft.note.sections.firstIndex(where: { $0.frameIDs.contains { Placed.ref($0) == ref } }) else { continue }
                draft.note.sections[n].marks = (draft.note.sections[n].marks ?? [:]).merging([ref: marks]) { $1 }
            }
            draft.toMark?.removeFirst(now.count)
            checkpoint.draft = draft
            try db.save(checkpoint, for: id)
        }
    }

    /// For models that do better with little at a time: first what comes when, then one section after
    /// the other from its own stretch of the recording. Every section is saved.
    private func writeSections(_ id: String, _ duration: Double, _ draft: inout NoteDraft, checkpoint: inout Checkpoint, ai: AI) async throws {
        let db = library.db, client = ai.client, limits = ai.limits, language = settings.noteLanguageName, directory = library.framesDirectory(id)
        let lines = try db.lines(id), screen = try db.screen(id), frames = try db.frames(id).filter { !$0.isCaptured }
        func said(_ start: Double, _ end: Double) -> [TranscriptLine] { lines.filter { $0.start >= start && ($0.start < end || end >= duration) } }
        func written(_ start: Double, _ end: Double, from zero: Double) -> String {
            said(start, end).map { "[\(Timecode.string($0.start - zero))] \($0.speaker): \($0.text)" }.joined(separator: "\n")
        }
        func shown(_ start: Double, _ end: Double, from zero: Double) -> String {
            screen.filter { $0.end > start && $0.start < end }.listed(besides: said(start, end), limit: limits.screen, offset: zero)
        }
        /// An answer that makes no sense is asked for again.
        func ask<T>(_ parts: [AIPart], _ schema: [String: Any], _ read: (String) -> T?) async throws -> T {
            for attempt in 1... {
                do {
                    let raw = try await client.runJob(model: ai.model, parts: parts, schema: schema)
                    #if DEBUG
                    if ProcessInfo.processInfo.environment["OMNI_OUT"] != nil { print("RAW \(raw.count)", raw.prefix(1500), raw.count > 1500 ? "… " + raw.suffix(300) : "") }
                    #endif
                    guard let answer = read(raw) else { throw AIError(kind: .badOutput) }
                    return answer
                } catch let error as AIError where error.isRetryable && attempt < 3 { try Task.checkCancellation() }
            }
            throw AIError(kind: .badOutput)
        }
        func progress(_ until: Double) { report(id, L("整理笔记"), 0.76 + 0.13 * until / duration) }

        progress(draft.until)
        let judged = limits.seesPictures ? await Task.detached(priority: .userInitiated) { StillSelector.candidates(frames, screen: screen, speech: lines, directory: directory, from: 0) }.value : []
        while draft.until < duration - 0.3 {
            guard let item = library.item(id) else { throw CancellationError() }
            try Task.checkCancellation()
            if (draft.outline ?? []).isEmpty {
                let start = draft.until, end = PartPlan.end(from: start, to: duration, length: limits.part, lines: lines), count = Prompts.sections(end - start, settings.length)
                let speech = written(start, end, from: start), text = shown(start, end, from: start), known = item.kindIsManual ? item.kind : draft.kind
                if speech.isEmpty && text.isEmpty {
                    // Only the pictures say anything, and those are looked at section by section.
                    if judged.isEmpty { draft.until = end; continue }
                    let size = (end - start) / Double(count)
                    draft.outline = (1...count).map { n in
                        let from = start + Double(n - 1) * size
                        return Stretch(start: from, end: n == count ? end : from + size, title: String(n))
                    }
                } else {
                    let found = try await ask([.text(Prompts.outline(title: item.title, duration: end - start, kind: known, sections: count, before: draft.note.sections.map(\.title),
                                                                     language: language, transcript: speech, screen: text)), .text(Prompts.reminder(language: language))],
                                              Prompts.outlineSchema(sections: count)) { ModelOutput.outline($0, from: start, to: end).flatMap { $0.stretches.count * 2 >= count ? $0 : nil } }
                    draft.outline = found.stretches
                    if draft.kind == nil { draft.kind = found.kind }
                    if draft.tags.isEmpty { draft.tags = Array(found.tags.prefix(4)) }
                }
                checkpoint.draft = draft
                try db.save(checkpoint, for: id)
            }
            guard let outline = draft.outline, let now = outline.first else { break }
            let stills = StillSelector.best(judged.filter { $0.frame.time >= now.start && ($0.frame.time < now.end || now.end >= duration) }, limit: Self.stillsPerSection)
            let aliases = Dictionary(uniqueKeysWithValues: stills.enumerated().map { ("F\($0 + 1)", $1.frame) }), done = draft.note.sections
            let kind: ContentKind = item.kindIsManual ? item.kind : draft.kind ?? .general
            let before = done.last.map { "\($0.title)\n\($0.plainBody)" } ?? "", titles = done.map(\.title) + outline.map(\.title)
            let task = Prompts.section(done.count + 1, of: titles, before: before, forms: done.suffix(2).map(\.form), transcript: written(now.start, now.end, from: 0),
                                       screen: shown(now.start, now.end, from: 0), pictures: stills.count, language: language)
            var parts: [AIPart] = [.text(Prompts.section(title: item.title, kind: kind, length: settings.length, language: language)), .text(task)]
            for (n, still) in stills.enumerated() {
                guard let image = MediaTools.thumbnail(directory.appendingPathComponent(still.frame.file), maxPixels: still.isDetailed ? 1600 : 1280), let data = MediaTools.jpeg(image, quality: 0.8) else { continue }
                parts += [.text("F\(n + 1) at \(Timecode.string(still.frame.time))"), .image(data, still.isDetailed ? .ultraHigh : .high)]
            }
            parts.append(.text("END OF THE MATERIAL.\nNow write section \(done.count + 1), \"\(now.title)\", in \(language)."))
            var section = try await ask(parts, Prompts.sectionSchema) { ModelOutput.section($0, frames: aliases, start: now.start) }
            section.start = now.start
            draft.note.sections.append(section)
            if draft.cover == nil { draft.cover = section.frameIDs.first.flatMap { ref in frames.first { $0.id == ref }?.file } }
            draft.outline = Array(outline.dropFirst())
            draft.until = now.end
            if draft.overviews.isEmpty { draft.overviews = [""] }
            checkpoint.draft = draft
            try db.save(checkpoint, for: id)
            progress(draft.until)
        }
        draft.until = duration
    }

    /// As many as a small model still tells apart.
    private static let stillsPerSection = 4

    // MARK: Choosing stills

    /// The stills one part of the notes is written from. If the AI is of no help, what this
    /// Mac found counts.
    private func chooseStills(_ id: String, start: Double, end: Double, lines: [TranscriptLine], ai: AI) async throws -> [ChosenStill] {
        let db = library.db, directory = library.framesDirectory(id), title = library.item(id)?.title ?? "", duration = library.item(id)?.duration ?? end
        let frames = try db.frames(id).filter { !$0.isCaptured && $0.time >= start && ($0.time < end || end >= duration) }
        guard !frames.isEmpty else { return [] }
        let screen = try db.screen(id).filter { $0.end > start && $0.start < end }
        let all = await Task.detached(priority: .userInitiated) { StillSelector.candidates(frames, screen: screen, speech: lines, directory: directory, from: start) }.value
        try Task.checkCancellation()
        let limit = ai.limits.stills
        guard all.count > min(StillSelector.fewEnough, ai.limits.stills) else { return all.map { ChosenStill(id: $0.frame.id, isDetailed: $0.isDetailed) } }

        guard ai.limits.seesPictures else { return StillSelector.best(all, limit: limit).map { ChosenStill(id: $0.frame.id, isDetailed: $0.isDetailed) } }
        let candidates = StillSelector.best(all, limit: ai.limits.candidates)
        let sheets = await Task.detached(priority: .userInitiated) { StillSelector.sheets(candidates, directory: directory, offset: start) }.value
        let prompt = Prompts.stills(title: title, duration: end - start, candidates: candidates.enumerated().map {
            ("C\($0 + 1)", Timecode.string($1.frame.time - start), String($1.newText.prefix(160)))
        }, transcript: lines.map { "[\(Timecode.string($0.start - start))] \($0.text)" }.joined(separator: "\n"), limit: limit)
        for _ in 0..<2 {
            do {
                // Not a cheaper model: everything the notes can show depends on this choice.
                let raw = try await ai.client.runJob(model: ai.model, parts: [.text(prompt)] + sheets.map { .image($0, .ultraHigh) }, schema: Prompts.stillsSchema)
                guard let answer = ModelOutput.stills(raw, count: candidates.count) else { continue }
                var chosen = answer.prefix(limit).map { (frame: candidates[$0.index].frame, isDetailed: $0.isDetailed || candidates[$0.index].isDetailed) }
                // Even a conversation gets a few pictures, for the cover and to show who speaks.
                if chosen.count < 3 {
                    chosen += StillSelector.best(candidates, limit: 3).filter { c in !chosen.contains { $0.frame.id == c.frame.id } }.map { ($0.frame, $0.isDetailed) }
                }
                return chosen.sorted { $0.frame.time < $1.frame.time }.map { ChosenStill(id: $0.frame.id, isDetailed: $0.isDetailed) }
            } catch let error as AIError where error.isRetryable { continue }
        }
        return StillSelector.best(candidates, limit: min(40, limit)).map { ChosenStill(id: $0.frame.id, isDetailed: $0.isDetailed) }
    }

    /// Gives the notes on several parts one overview, one mind map and one list of takeaways.
    private func combine(_ id: String, _ draft: inout NoteDraft, _ duration: Double, checkpoint: inout Checkpoint, ai: AI) async throws {
        let client = ai.client
        var failures = 0
        while true {
            report(id, L("汇总各部分"), 0.9)
            guard let item = library.item(id) else { throw CancellationError() }
            if checkpoint.pendingJob == nil {
                checkpoint.pendingJob = try await client.startJob(model: ai.model, parts: [.text(ai.reminding(Prompts.combine(
                    title: item.title, duration: duration, draft: draft, language: settings.noteLanguageName, limit: ai.limits.material), settings.noteLanguageName))], schema: Prompts.combineSchema)
                try library.db.save(checkpoint, for: id)
            }
            do {
                let raw = try await wait(id, &checkpoint, client)
                guard let whole = ModelOutput.note(raw, frames: [:], duration: duration), !whole.note.overview.isEmpty else { throw AIError(kind: .badOutput) }
                draft.note.overview = whole.note.overview
                if !whole.note.highlights.isEmpty { draft.note.highlights = whole.note.highlights }
                draft.note.diagrams = whole.note.diagrams
                if !whole.tags.isEmpty { draft.tags = whole.tags }
                return
            } catch let error as AIError where error.isRetryable && failures < 2 {
                failures += 1
            }
        }
    }

    // MARK: Watching

    /// Makes a small copy of the part and uploads it.
    private func upload(_ watch: Watch, _ plan: WatchPlan, _ id: String, url: URL, checkpoint: inout Checkpoint, client: GeminiClient) async throws -> AIPart {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("omnivideo-\(id)-watch.mp4")
        defer { try? FileManager.default.removeItem(at: work) }
        report(id, L("准备视频"), 0.02)
        try await Converter.clip(url, start: watch.start, end: watch.end, fps: plan.clipRate, sound: plan.hasSound, to: work) { value in
            Task { @MainActor in self.report(id, L("准备视频"), 0.02 + 0.38 * value) }
        }
        report(id, L("上传视频"), 0.4)
        let file = try await client.upload(work, mimeType: "video/mp4")
        checkpoint.uploadedFile = file.name
        return .video(file, fps: plan.fps)
    }

    /// Adds what can be seen in one part to the notes.
    private func watch(_ watch: Watch, _ id: String, url: URL, checkpoint: inout Checkpoint, client: GeminiClient) async throws {
        let db = library.db, whole = watch
        try dropLostJob(id, &checkpoint, client)
        var watch = watch, failures = 0, found = false
        while true {
            guard let item = library.item(id) else { throw CancellationError() }
            // A long stretch is watched in parts, and what each adds is kept.
            let speech = try db.lines(id)
            watch.end = (checkpoint.pendingJob == nil ? nil : checkpoint.pendingChunkEnd) ?? PartPlan.end(from: watch.start, to: whole.end, lines: speech)
            let length = watch.end - watch.start
            if checkpoint.pendingJob == nil {
                let all = try db.lines(id), lines = all.filter { $0.end > watch.start && $0.start < watch.end }
                let sections = try db.note(id)?.sections ?? []
                let known = sections.enumerated().filter { n, s in s.start < watch.end && (n + 1 < sections.count ? sections[n + 1].start : .infinity) > watch.start }
                    .map { "\($1.title)\n\($1.plainBody)" }.joined(separator: "\n\n")
                let clip = try await upload(watch, WatchPlan(watch.start...watch.end, hasSpeech: !all.isEmpty), id, url: url, checkpoint: &checkpoint, client: client)
                report(id, L("AI 正在看视频"), 0.6)
                checkpoint.pendingJob = try await client.startJob(model: settings.watchingModel.rawValue, parts: [clip, .text(Prompts.watch(
                    title: item.title, length: length,
                    transcript: lines.map { "[\(Timecode.string(max(0, $0.start - watch.start)))] \($0.speaker): \($0.text)" }.joined(separator: "\n"),
                    known: known, language: settings.noteLanguageName))], schema: Prompts.watchSchema)
                checkpoint.pendingChunkEnd = watch.end
                try db.save(checkpoint, for: id)
            }
            report(id, L("AI 正在看视频"), 0.6)
            do {
                let raw = try await wait(id, &checkpoint, client)
                guard let seen = ModelOutput.watch(raw, offset: watch.start, length: length) else { throw AIError(kind: .badOutput) }
                var added: [NoteSection] = []
                for (section, pictures) in seen {
                    var section = section
                    var refs: [String: String] = [:]
                    for (n, time) in pictures.enumerated() {
                        let key = "u" + UUID().uuidString.prefix(8)
                        guard let frame = try? await MediaTools.capture(from: url, at: time, id: "\(id)/\(key)", file: "\(key).jpg", in: library.framesDirectory(id)) else { continue }
                        try db.add(frame, to: id)
                        section.frameIDs.append(frame.id)
                        refs["P\(n + 1)"] = Placed.ref(frame.id)
                    }
                    section.body = ModelOutput.place(section.body) { refs[$0] }
                    added.append(section)
                }
                // Read again, because the notes may have been edited in the meantime.
                var note = try db.note(id) ?? Note(overview: "", highlights: [], actions: [], sections: [])
                for section in added {
                    note.sections.insert(section, at: note.sections.firstIndex { $0.start > section.start } ?? note.sections.count)
                }
                try db.save(note, for: id)
                found = found || !added.isEmpty
                failures = 0
                if watch.end >= whole.end - 0.3 { break }
                watch.start = watch.end
                checkpoint.watch = Watch(start: watch.start, end: whole.end, isWhole: false)
                try db.save(checkpoint, for: id)
                library.touch(id)
            } catch let error as AIError where error.isRetryable && failures < 2 {
                failures += 1
            }
        }
        if !found { library.notice = L("AI 看完了这一段，没有发现笔记里还缺什么。") }
        checkpoint.watch = nil
        try db.save(checkpoint, for: id)
    }

    /// Waits for the pending job, then forgets it whether or not it worked. Stays pending when
    /// interrupted, or when the network is down, so that it can be picked up again.
    private func wait(_ id: String, _ checkpoint: inout Checkpoint, _ client: any AIClient) async throws -> String {
        let result: Result<String, Error>
        do { result = .success(try await client.waitForJob(checkpoint.pendingJob ?? "")) } catch { result = .failure(error) }
        try Task.checkCancellation()
        if case .failure(let error as AIError) = result, [.network, .quota, .invalidKey].contains(error.kind) { throw error }
        if let file = checkpoint.uploadedFile, let client = client as? GeminiClient { Task { await client.deleteFile(file) } }
        checkpoint.pendingJob = nil
        checkpoint.pendingChunkEnd = nil
        checkpoint.uploadedFile = nil
        try library.db.save(checkpoint, for: id)
        return try result.get()
    }

    private func uploadAudio(_ id: String, url: URL, start: Double, end: Double, client: GeminiClient) async throws -> GeminiFile? {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("omnivideo-\(id)-full.m4a")
        defer { try? FileManager.default.removeItem(at: work) }
        guard let chunk = try await MediaTools.audioChunk(from: url, start: start, length: end - start, duration: end, to: work),
              !chunk.isSilent else { return nil }
        return try await client.upload(work, mimeType: "audio/m4a")
    }

    // MARK: Notifications

    private func notify(_ id: String, success: Bool) {
        guard quiet.remove(id) == nil, notifies, !NSApplication.shared.isActive, let item = library.item(id) else { return }
        let content = UNMutableNotificationContent()
        content.title = success ? L("整理好了") : L("处理失败")
        content.body = item.title
        content.userInfo = ["item": id]
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }
}
