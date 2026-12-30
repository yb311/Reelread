import Foundation
import Observation

/// A question to check what one remembers, with the moment in the video that answers it.
struct Card: Identifiable, Equatable, Sendable {
    var id = UUID().uuidString
    var question = ""
    var answer = ""
    var time: Double?
    /// The user knew it the last time.
    var isKnown = false
}

/// The cards of one video.
@MainActor @Observable
final class CardDeck {
    let document: VideoDocument
    private(set) var cards: [Card]
    private(set) var isWriting = false
    var error: String?
    /// Whose answer is shown, and which is being written on.
    var open: Set<String> = []
    var editing: String?
    /// Leaves out what is known. Those marked meanwhile stay until this is chosen again.
    var showsUnknownOnly = false { didSet { hidden = showsUnknownOnly ? Set(cards.filter(\.isKnown).map(\.id)) : []; open = [] } }
    private var hidden: Set<String> = []

    @ObservationIgnored private let library: Library

    init(document: VideoDocument, library: Library) {
        (self.document, self.library) = (document, library)
        cards = (try? library.db.cards(document.id)) ?? []
    }

    var shown: [Card] { cards.filter { !hidden.contains($0.id) } }
    var known: Int { cards.count { $0.isKnown } }

    private func change(_ new: [Card]) {
        guard new != cards else { return }
        cards = new
        library.attempt { try library.db.replaceCards(cards, for: document.id) }
    }

    func answer(_ id: String, known: Bool) {
        change(cards.map { var card = $0; if card.id == id { card.isKnown = known }; return card })
        open.remove(id)
    }

    /// A card without a question or an answer is gone.
    func write(_ id: String, question: String, answer: String) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines), answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        editing = nil
        if question.isEmpty && answer.isEmpty { return remove(id) }
        change(cards.map { var card = $0; if card.id == id { (card.question, card.answer) = (question, answer) }; return card })
    }

    func remove(_ id: String) { change(cards.filter { $0.id != id }) }

    /// Where the video is now.
    func add(at time: Double?) {
        let card = Card(time: time)
        change(cards + [card])
        editing = card.id
    }

    func forgetAll() {
        change(cards.map { var card = $0; card.isKnown = false; return card })
        showsUnknownOnly = false
    }

    /// Has the AI write cards from the notes, or more of them.
    func make(ai: AI?, language: String) {
        guard !isWriting, let note = document.note else { return }
        guard let ai else { error = L("先在设置里选好写笔记的 AI。"); return }
        error = nil
        isWriting = true
        let duration = library.item(document.id)?.duration ?? 0, count = min(24, max(6, note.sections.count * 2 + 2))
        var material = "NOTES\n\(Marker.plain(note.overview))\n" + note.sections.map { "[\(Timecode.string($0.start))] \($0.title)\n\($0.plainBody)" }.joined(separator: "\n\n")
        material = String(material.prefix(ai.limits.material))
        // Only where all of it fits, or the questions would be about the beginning.
        let recording = document.material(0, .infinity, limit: .max)
        if material.utf8.count + recording.utf8.count <= ai.limits.material { material += "\n\nRECORDING\n" + recording }
        let prompt = ai.reminding(Prompts.cards(count: count, existing: cards.map(\.question), material: material, language: language), language)
        Task {
            do {
                let raw = try await Meter.$current.withValue(document.meter) { try await ai.client.runJob(model: ai.model, parts: [.text(prompt)], schema: Prompts.cardsSchema) }
                let new = ModelOutput.cards(raw, duration: duration)
                if new.isEmpty { error = L("没有找到更多值得问的内容。") } else { change((cards + new).sorted { ($0.time ?? .infinity) < ($1.time ?? .infinity) }) }
            } catch { self.error = error.localizedDescription }
            isWriting = false
        }
    }
}
