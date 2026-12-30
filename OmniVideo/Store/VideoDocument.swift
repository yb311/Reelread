import Foundation
import Observation

/// An opened video: its stills, transcript and notes, with editing and undo.
@MainActor @Observable
final class VideoDocument {
    let id: String
    private(set) var frames: [Frame] = []
    /// All text that appears in the picture.
    private(set) var screen: [ScreenLine] = []
    private(set) var lines: [TranscriptLine] = []
    private(set) var note: Note?
    var selection: Set<String> = []
    private(set) var canUndo = false

    @ObservationIgnored private let library: Library
    @ObservationIgnored private var undoStack: [(lines: [TranscriptLine]?, note: Note?)] = []
    @ObservationIgnored private var anchor: String?

    init(id: String, library: Library) {
        self.id = id
        self.library = library
        reload()
    }

    func reload() {
        library.attempt {
            frames = try library.db.frames(id)
            screen = try library.db.screen(id)
            let newLines = try library.db.lines(id)
            let newNote = try library.db.note(id)
            // New results replace the text that older undo steps refer to.
            if newLines != lines || newNote != note { undoStack = []; canUndo = false }
            let isNew = newNote != note
            (lines, note) = (newLines, newNote)
            if isNew { editor?.reload() }
        }
        selection.formIntersection(lines.map(\.id))
    }

    var speakers: [String] {
        var seen = Set<String>()
        return lines.map(\.speaker).filter { seen.insert($0).inserted }
    }

    func frame(_ id: String) -> Frame? { frames.first { $0.id == id } }

    /// What is pointed out in a still, wherever it is in the notes.
    func marks(of frame: Frame) -> [StillMark] {
        let ref = Placed.ref(frame.id)
        return note?.sections.lazy.compactMap { $0.marks?[ref] }.first ?? []
    }

    func screenText(at time: Double) -> String { screen.showing(at: time).map(\.text).joined(separator: "\n") }

    func frame(near time: Double) -> Frame? { frames.showing(at: time) }

    // MARK: Editing

    private func change(_ body: () -> Void) {
        let old = (lines, note)
        body()
        if old.0 == lines, old.1 == note { return }
        // Only what changed, since the notes may be written on in between.
        undoStack.append((old.0 == lines ? nil : old.0, old.1 == note ? nil : old.1))
        if undoStack.count > 50 { undoStack.removeFirst() }
        save(old.0, old.1)
        canUndo = true
    }

    private func save(_ oldLines: [TranscriptLine], _ oldNote: Note?) {
        library.attempt {
            if oldLines != lines { try library.db.replaceLines(lines, for: id) }
            if oldNote != note, let note { try library.db.save(note, for: id) }
        }
        if let note { library.update(id) { $0.overview = Marker.plain(note.overview, comments: false) } }
    }

    // MARK: Material for the AI

    var meter: Meter { Meter(item: id, db: library.db) }

    /// What is said and shown in a part of the video.
    func material(_ start: Double, _ end: Double, limit: Int) -> String {
        Annotator.material(lines, screen, start, end, limit: limit)
    }

    // MARK: Diagrams

    /// Sections a diagram is being drawn for, and "" for the whole video.
    private(set) var drawing: Set<String> = []
    private(set) var drawingErrors: [String: String] = [:]
    /// Where in a section the diagram goes that is being drawn, or could not be.
    private(set) var drawingPlaces: [String: TextPlace] = [:]
    /// Has the notes while the video is open. What is added to them then goes in there, where it can be
    /// undone and does not get in the way of what is being written.
    @ObservationIgnored weak var editor: NoteEditor?

    /// The editor has the notes from here on, with its own way back.
    func handOver() { undoStack.removeAll { $0.note != nil }; canUndo = !undoStack.isEmpty }

    func dismissDrawingError(_ section: String?) { (drawingErrors[section ?? ""], drawingPlaces[section ?? ""]) = (nil, nil) }

    /// Adds a diagram to a section, or to those of the whole video.
    private func add(_ diagram: Diagram, to section: String?, at place: TextPlace?) {
        if let editor, editor.isReady { return editor.insert(NoteTree.diagram(diagram), in: section) }
        guard let section else { return editNote { $0.diagrams = ($0.diagrams ?? []) + [diagram] } }
        editSection(section) {
            $0.diagrams = ($0.diagrams ?? []) + [diagram]
            if let place { $0.place(diagram.ref, at: place.line(in: $0.body)) }
        }
    }

    /// Adds a still below the text of a section.
    func add(_ frame: Frame, to section: String) {
        let tree = NoteTree(itemID: id, frames: [frame]) { self.screenText(at: $0) }
        if let editor, editor.isReady, let still = tree.still(Placed(ref: Placed.ref(frame.id))) { return editor.insert(still, in: section, isCapture: true) }
        editSection(section) { $0.frameIDs.append(frame.id) }
    }

    /// What was written in the editor, which has its own way back.
    func set(_ new: Note) {
        guard new != note else { return }
        let old = note
        note = new
        save(lines, old)
    }

    /// `kind` nil lets the AI choose the one that fits. `line` is the line of the section's text
    /// the diagram goes in front of; without it, it goes below the text.
    func draw(_ kind: Diagram.Kind?, for section: String?, at line: Int? = nil, ai: AI?, settings: AppSettings) {
        let key = section ?? ""
        guard !drawing.contains(key), let note else { return }
        let place = line.flatMap { line in note.sections.first { $0.id == section }.map { TextPlace($0.body, line) } }
        drawingPlaces[key] = place
        guard let ai else { drawingErrors[key] = L("先在设置里选好写笔记的 AI。"); return }
        var text = "", existing = note.diagrams ?? []
        if let section, let i = note.sections.firstIndex(where: { $0.id == section }) {
            let part = note.sections[i]
            existing += part.diagrams ?? []
            let end = note.sections.first { $0.start > part.start }?.start ?? .infinity
            let body = place.map { [$0.before, Prompts.diagramPlace, $0.after].map { NoteSection.plain($0).trimmingCharacters(in: .newlines) }.joined(separator: "\n\n") } ?? part.plainBody
            text = "NOTES\n\(part.title)\n\(body)\n\nRECORDING\n" + material(part.start, end, limit: min(60_000, ai.limits.material))
        } else {
            text = "NOTES\n\(Marker.plain(note.overview))\n" + note.sections.map { "[\(Timecode.string($0.start))] \($0.title)\n\($0.plainBody)" }.joined(separator: "\n")
            // Only the beginning of a long recording would fit, which would tilt the diagram towards it.
            let recording = material(0, .infinity, limit: .max)
            if recording.utf8.count <= ai.limits.material { text += "\n\nRECORDING\n" + recording }
        }
        let prompt = ai.reminding(Prompts.diagram(kind, existing: existing, isPlaced: place != nil, material: text, language: settings.noteLanguageName), settings.noteLanguageName)
        let duration = library.item(id)?.duration ?? 0
        drawing.insert(key)
        drawingErrors[key] = nil
        Task {
            do {
                let raw = try await Meter.$current.withValue(meter) { try await ai.client.generate(model: ai.model, system: nil, messages: [ChatMessage(fromUser: true, text: prompt)]) }
                if let diagram = ModelOutput.diagram(ModelOutput.json(raw), duration: duration) {
                    add(diagram, to: section, at: place)
                    drawingPlaces[key] = nil
                } else { drawingErrors[key] = L("这部分内容不适合画成这种图。") }
            } catch { drawingErrors[key] = error.localizedDescription }
            drawing.remove(key)
        }
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        let old = (lines, note)
        (lines, note) = (last.lines ?? lines, last.note ?? note)
        save(old.0, old.1)
        selection.formIntersection(lines.map(\.id))
        canUndo = !undoStack.isEmpty
    }

    func editNote(_ body: (inout Note) -> Void) {
        guard var copy = note else { return }
        body(&copy)
        change { note = copy }
    }

    func editSection(_ sectionID: String, _ body: (inout NoteSection) -> Void) {
        editNote { note in
            if let i = note.sections.firstIndex(where: { $0.id == sectionID }) { body(&note.sections[i]) }
        }
    }

    func setText(_ text: String, of lineID: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        change { if let i = lines.firstIndex(where: { $0.id == lineID }) { lines[i].text = trimmed } }
    }

    /// Everywhere in the transcript.
    func renameSpeaker(_ old: String, to new: String) {
        let name = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        change { for i in lines.indices where lines[i].speaker == old { lines[i].speaker = name } }
    }

    /// Only the given lines.
    func setSpeaker(_ name: String, for ids: Set<String>) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        change { for i in lines.indices where ids.contains(lines[i].id) { lines[i].speaker = name } }
    }

    func delete(_ ids: Set<String>) {
        change { lines.removeAll { ids.contains($0.id) } }
        selection.subtract(ids)
    }

    func setTranslation(_ text: String, of lineID: String) {
        change { if let i = lines.firstIndex(where: { $0.id == lineID }) { lines[i].translation = text.trimmingCharacters(in: .whitespacesAndNewlines) } }
    }

    var isTranslated: Bool { lines.contains { !$0.translation.isEmpty } }

    /// Joins the lines into the first of them.
    func merge(_ ids: Set<String>) {
        let chosen = lines.filter { ids.contains($0.id) }
        guard chosen.count > 1, let first = chosen.first else { return }
        change {
            guard let i = lines.firstIndex(where: { $0.id == first.id }) else { return }
            lines[i].text = Self.join(chosen.map(\.text))
            // Half a translation would be misleading.
            lines[i].translation = chosen.allSatisfy { !$0.translation.isEmpty } ? Self.join(chosen.map(\.translation)) : ""
            lines[i].end = chosen.map(\.end).max() ?? first.end
            lines.removeAll { ids.contains($0.id) && $0.id != first.id }
        }
        selection = [first.id]
    }

    /// Chinese and Japanese are joined without spaces.
    nonisolated static func join(_ parts: [String]) -> String {
        parts.reduce("") { result, next in
            guard let a = result.unicodeScalars.last, let b = next.unicodeScalars.first else { return result + next }
            return result + (a.value < 0x2E80 || b.value < 0x2E80 ? " " : "") + next
        }
    }

    // MARK: Selection

    func select(_ id: String, extending: Bool) {
        if extending, let anchor, let a = lines.firstIndex(where: { $0.id == anchor }), let b = lines.firstIndex(where: { $0.id == id }) {
            selection.formUnion(lines[min(a, b)...max(a, b)].map(\.id))
        } else {
            selection.formSymmetricDifference([id])
            anchor = id
        }
    }

    // MARK: Stills

    /// Saves the picture at `time` and returns it.
    func capture(at time: Double) async throws -> Frame {
        guard let item = library.item(id), let url = library.playbackURL(item) else { throw MediaError.missing }
        let key = "u" + UUID().uuidString.prefix(8)
        let frame = try await MediaTools.capture(from: url, at: time, id: "\(id)/\(key)", file: "\(key).jpg", in: library.framesDirectory(id))
        try library.db.add(frame, to: id)
        frames = try library.db.frames(id)
        return frame
    }
}

/// A place between two lines of a text that is found again after the text was edited.
struct TextPlace: Equatable, Sendable {
    let before: String, after: String

    init(_ text: String, _ line: Int) {
        let lines = text.components(separatedBy: "\n"), n = min(max(line, 0), lines.count)
        (before, after) = (lines[..<n].joined(separator: "\n"), lines[n...].joined(separator: "\n"))
    }

    func line(in text: String) -> Int {
        let lines = text.components(separatedBy: "\n"), head = before.components(separatedBy: "\n"), tail = after.components(separatedBy: "\n")
        if before.isEmpty { return 0 }
        if after.isEmpty { return lines.count }
        if lines.starts(with: head) { return head.count }
        if lines.reversed().starts(with: tail.reversed()) { return lines.count - tail.count }
        // Both sides were changed: by the nearest line that is still there.
        func words(_ list: [String]) -> [String] { list.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty } }
        for line in words(tail) { if let n = lines.firstIndex(of: line) { return n } }
        for line in words(head).reversed() { if let n = lines.lastIndex(of: line) { return n + 1 } }
        return lines.count
    }
}
