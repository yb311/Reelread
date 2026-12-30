import Foundation

/// Imports finished results (`.ovtest.json`), the same format the website reads.
enum ResultsFile {
    static let suffix = ".ovtest.json"

    @MainActor
    static func load(_ url: URL, into library: Library) -> Int {
        guard let data = try? Data(contentsOf: url), let json = try? JSONSerialization.jsonObject(with: data) else { return 0 }
        let entries = json as? [[String: Any]] ?? (json as? [String: Any]).map { [$0] } ?? []
        let base = String(url.lastPathComponent.dropLast(suffix.count))
        var added = 0
        for (n, entry) in entries.enumerated() {
            let summary = (entry["summary"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rows = entry["transcript"] as? [[String: Any]] ?? []
            var lines = rows.compactMap { row -> TranscriptLine? in
                guard let text = row["text"] as? String, !text.isEmpty else { return nil }
                return TranscriptLine(start: Timecode.parse(row["timestamp"] as? String ?? "") ?? 0, end: 0,
                                      speaker: row["speaker"] as? String ?? "Speaker", text: text)
            }
            lines = Subtitles.withEndTimes(lines, duration: 0)
            guard !summary.isEmpty || !lines.isEmpty else { continue }
            var item = MediaItem(title: entry["name"] as? String ?? (entries.count > 1 ? "\(base) \(n + 1)" : base), path: "")
            item.hasVideo = false
            item.duration = lines.last?.end ?? 0
            item.mode = summary.isEmpty ? .transcriptOnly : lines.isEmpty ? .notesOnly : .both
            item.status = .ready
            library.insert(item)
            library.attempt {
                if !lines.isEmpty { try library.db.replaceLines(lines, for: item.id) }
                if !summary.isEmpty { try library.db.save(note(fromMarkdown: summary), for: item.id) }
                try library.db.save(Checkpoint(framesDone: true, transcriptDone: true, notesDone: true), for: item.id)
            }
            added += 1
        }
        return added
    }

    static func note(fromMarkdown text: String) -> Note {
        var sections: [NoteSection] = [], intro: [String] = []
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("## ") || line.hasPrefix("# ") {
                sections.append(NoteSection(start: 0, title: line.trimmingCharacters(in: CharacterSet(charactersIn: "# ")), body: ""))
            } else if sections.isEmpty {
                intro.append(line)
            } else {
                sections[sections.count - 1].body += line + "\n"
            }
        }
        for i in sections.indices { sections[i].body = sections[i].body.trimmingCharacters(in: .whitespacesAndNewlines) }
        return Note(overview: intro.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines),
                    highlights: [], actions: [], sections: sections)
    }
}
