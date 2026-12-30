import Foundation

/// Points things out in a still: when asked to, and by itself where it helps most in notes just written.
enum Annotator {
    /// `asked` is what `choose` found. Without it, the AI decides.
    static func marks(in frame: Frame, at url: URL, of section: NoteSection?, asked: String = "", lines: [TranscriptLine], screen: [ScreenLine], ai: AI, language: String) async throws -> [StillMark] {
        let ref = Placed.ref(frame.id), caption = Placed.all(in: section?.body ?? "").first { $0.ref == ref }?.caption ?? ""
        let prompt = ai.reminding(Prompts.annotate(notes: section.map { "\($0.title)\n\($0.plainBody)" } ?? "", caption: caption, asked: asked,
                                                   said: material(lines, screen, frame.time - 40, frame.time + 15, limit: 4000),
                                                   shown: screen.showing(at: frame.time).map(\.text).joined(separator: "\n"), language: language), language)
        guard let image = await Task.detached(operation: { MediaTools.thumbnail(url, maxPixels: 1600).flatMap { MediaTools.jpeg($0, quality: 0.85) } }).value else { throw MediaError.unreadable }
        let marks = ModelOutput.annotations(try await ai.client.runJob(model: ai.model, parts: [.image(image, .ultraHigh), .text(prompt)], schema: Prompts.annotationSchema))
        return asked.isEmpty ? marks : Array(marks.prefix(3))
    }

    /// The stills of the notes in which the thing they are about is hard to find. Often none.
    static func choose(in sections: [NoteSection], frames: [String: Frame], directory: URL, ai: AI) async throws -> [Pointed] {
        let all = sections.flatMap { section in
            Placed.all(in: section.body).compactMap { placed in frames[placed.ref].map { (frame: $0, ref: placed.ref, title: section.title, caption: placed.caption, text: String(section.plainBody.replacing("\n", with: " ").prefix(260))) } }
        }
        var found: [Pointed] = []
        // Two sheets at a time, so that there is always something to compare with.
        for start in stride(from: 0, to: all.count, by: 18) {
            let some = Array(all[start..<min(start + 18, all.count)]), limit = (some.count + 1) / 2
            let sheets = await Task.detached { StillSelector.sheets(some.map { .init(frame: $0.frame, hold: 0, newText: "") }, directory: directory, offset: 0) }.value
            let prompt = Prompts.pointing(some.enumerated().map { ("C\($0 + 1)", $1.title, $1.caption, $1.text) }, limit: limit)
            let raw = try await ai.client.runJob(model: ai.model, parts: [.text(prompt)] + sheets.map { .image($0, .ultraHigh) }, schema: Prompts.pointingSchema(limit: limit))
            #if DEBUG
            if ProcessInfo.processInfo.environment["OMNI_OUT"] != nil { print("CHOICE", raw.replacing("\n", with: " ")) }
            #endif
            found += (ModelOutput.pointing(raw, count: some.count) ?? []).prefix(limit).map { Pointed(still: some[$0.index].ref, what: $0.asked) }
        }
        return found
    }

    /// What is said and shown in a stretch, in order.
    static func material(_ lines: [TranscriptLine], _ screen: [ScreenLine], _ start: Double, _ end: Double, limit: Int) -> String {
        let speech = lines.filter { $0.end > start && $0.start < end }.map { ($0.start, "\($0.speaker): \($0.text)") }
        let shown = screen.filter { $0.end > start && $0.start < end }.map { ($0.start, "(on screen) " + $0.text) }
        return String((speech + shown).sorted { $0.0 < $1.0 }.map { "[\(Timecode.string($0.0))] \($0.1)" }.joined(separator: "\n").prefix(limit))
    }
}
