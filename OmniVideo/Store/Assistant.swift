import Foundation
import Observation

/// One conversation: about a single video, or across the library.
@MainActor @Observable
final class Assistant {
    static let libraryScope = "library"

    let scope: String
    private(set) var messages: [ChatMessage] = []
    private(set) var isAnswering = false
    var draft = ""
    var error: String?
    /// Transcript lines the question is about.
    var quote: [TranscriptLine] = []

    @ObservationIgnored private let library: Library
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let ai: () -> AI?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(scope: String, library: Library, settings: AppSettings, ai: @escaping () -> AI?) {
        self.scope = scope
        self.library = library
        self.settings = settings
        self.ai = ai
        messages = (try? library.db.chat(scope)) ?? []
    }

    /// `items` maps the V-numbers used in citations, so the caller must keep their order.
    func ask(about items: [MediaItem]) {
        let question = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isAnswering else { return }
        guard let ai = ai() else {
            error = L("先在设置里选好回答问题的 AI。")
            return
        }
        var text = question
        if !quote.isEmpty {
            text = quote.map { "> [\(Timecode.string($0.start))] \($0.speaker): \($0.text)" }.joined(separator: "\n") + "\n\n" + question
        }
        let message = ChatMessage(fromUser: true, text: text)
        messages.append(message)
        library.attempt { try library.db.add(message, to: scope) }
        draft = ""
        quote = []
        send(ai, items)
    }

    func retry(about items: [MediaItem]) {
        guard let ai = ai(), messages.last?.fromUser == true, !isAnswering else { return }
        send(ai, items)
    }

    private func send(_ ai: AI, _ items: [MediaItem]) {
        error = nil
        isAnswering = true
        let system = Prompts.chat(context: Self.context(items, db: library.db, budget: ai.limits.material), multiple: scope == Self.libraryScope)
        let meter = Meter(item: scope == Self.libraryScope ? "" : scope, db: library.db)
        task = Task {
            do {
                var answer = try await Meter.$current.withValue(meter) { try await ai.client.generate(model: ai.model, system: system, messages: messages.suffix(20)) }
                if scope == Self.libraryScope { answer = Self.resolveCitations(answer, items) }
                let reply = ChatMessage(fromUser: false, text: answer)
                messages.append(reply)
                library.attempt { try library.db.add(reply, to: scope) }
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
            isAnswering = false
        }
    }

    func clear() {
        task?.cancel()
        messages = []
        error = nil
        library.attempt { try library.db.clearChat(scope) }
    }

    /// V-numbers only mean something for one question, so citations are stored with real ids.
    nonisolated static func resolveCitations(_ text: String, _ items: [MediaItem]) -> String {
        var result = text
        for (n, item) in items.enumerated().reversed() {
            result = result.replacingOccurrences(of: "[V\(n + 1) ", with: "[\(item.id) ")
        }
        return result
    }

    /// Everything known about the recordings. Notes always fit; transcripts and on-screen text are
    /// included until the budget is used up. The budget is in characters. A single recording may use
    /// it in tokens (about three bytes each), which leaves room for many more hours.
    nonisolated static func context(_ items: [MediaItem], db: Database, budget: Int = 600_000) -> String {
        let isSingle = items.count == 1
        func size(_ text: String) -> Int { isSingle ? text.utf8.count / 3 : text.count }
        var remaining = budget
        var blocks: [String] = []
        for (n, item) in items.enumerated() {
            var block = "### RECORDING V\(n + 1): \(item.title) (\(Timecode.string(item.duration)))\n"
            if let note = try? db.note(item.id) {
                block += "NOTES\n\(Marker.plain(note.overview))\n"
                block += note.sections.map { "[\(Timecode.string($0.start))] \($0.title)\n\($0.plainBody)" }.joined(separator: "\n") + "\n"
                block += note.actions.map { "TODO \($0.owner): \($0.text)" }.joined(separator: "\n") + "\n"
            }
            // Many recordings and little room: then at least what each one is about.
            let share = budget / items.count
            if size(block) > share {
                if let note = try? db.note(item.id) {
                    block = "### RECORDING V\(n + 1): \(item.title) (\(Timecode.string(item.duration)))\nNOTES\n\(Marker.plain(note.overview))\n" + note.sections.map { "[\(Timecode.string($0.start))] \($0.title)" }.joined(separator: "\n") + "\n"
                }
                if size(block) > share { block = String(block.prefix(max(60, block.count * share / size(block)))) + "\n" }
            }
            remaining -= size(block)
            blocks.append(block)
        }
        for (n, item) in items.enumerated() where remaining > 0 {
            let lines = (try? db.lines(item.id)) ?? []
            let speech = lines.map { "[\(Timecode.string($0.start))] \($0.speaker): \($0.text)" }.joined(separator: "\n")
            let screen = ((try? db.screen(item.id)) ?? []).listed(besides: lines, limit: isSingle ? 300_000 : 150_000)
            var extra = speech.isEmpty ? "" : "TRANSCRIPT\n\(speech)\n"
            if !screen.isEmpty { extra += "ON SCREEN\n\(screen)\n" }
            let used = size(extra)
            if used > remaining {
                extra = String(extra.prefix(extra.count * remaining / used)) + "\n(The rest did not fit. Later parts are only covered by the notes.)\n"
            }
            blocks[n] += extra
            remaining -= used
        }
        return blocks.joined(separator: "\n---\n\n")
    }
}
