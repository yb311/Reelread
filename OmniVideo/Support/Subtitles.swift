import Foundation

enum Subtitles {
    enum Format: String, CaseIterable { case srt, vtt, txt }

    /// Which language is shown or exported once there is a translation.
    enum Content: String, CaseIterable, Identifiable {
        case original, translated, both
        var id: String { rawValue }
        var title: String {
            switch self {
            case .original: L("原文")
            case .translated: L("译文")
            case .both: L("双语")
            }
        }
        /// Lines without a translation keep their original text.
        func text(_ line: TranscriptLine) -> String {
            if line.translation.isEmpty { return line.text }
            return switch self {
            case .original: line.text
            case .translated: line.translation
            case .both: line.text + "\n" + line.translation
            }
        }
    }

    // MARK: Long lines

    /// Two rows of about 42 letters, or 21 Chinese characters, fit comfortably on a picture.
    private static let maxWidth = 84

    private static func width(_ text: Substring) -> Int {
        text.unicodeScalars.reduce(0) { $0 + ($1.value >= 0x2E80 ? 2 : 1) }
    }

    /// Breaks lines too long for one subtitle, at the most natural place near the middle. The time
    /// is shared out by length.
    static func split(_ lines: [TranscriptLine]) -> [TranscriptLine] {
        lines.flatMap { line -> [TranscriptLine] in
            // A translation belongs to the whole line, so a translated line is left alone.
            guard line.translation.isEmpty, width(line.text[...]) > maxWidth else { return [line] }
            let pieces = Self.pieces(line.text[...])
            let total = Double(max(1, pieces.map { width($0) }.reduce(0, +)))
            var start = line.start
            return pieces.enumerated().map { n, piece in
                var part = line
                if n > 0 { part.id = UUID().uuidString }
                part.text = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                part.start = start
                start += (line.end - line.start) * Double(width(piece)) / total
                part.end = n == pieces.count - 1 ? line.end : start
                return part
            }
        }
    }

    /// Gives every word of a phrase a time. Where this Mac heard the same, it is the time it was heard;
    /// the rest is shared out by length, over the time in which there is sound.
    static func timed(_ text: String, voiced: [Bool], frame: Double = 0.02, offset: Double, heard: [SpokenWord] = []) -> [SpokenWord] {
        func isWide(_ c: Character) -> Bool { c.unicodeScalars.first!.value >= 0x2E80 }
        var words: [String] = [], isApart = false
        for c in text {
            // Each wide character is a word of its own. Marks stay with what they follow, and a space
            // begins the next word, as Whisper has it.
            if c.isWhitespace { isApart = true; continue }
            if let last = words.last?.last, !isApart, c.isPunctuation || !isWide(c) && !isWide(last) { words[words.count - 1].append(c) }
            else { words.append((isApart && !words.isEmpty || words.isEmpty && !isWide(c) ? " " : "") + String(c)) }
            isApart = false
        }
        let sound = voiced.indices.filter { voiced[$0] }
        guard let first = sound.first, let last = sound.last, !words.isEmpty else { return [] }
        let anchors = anchors(words, heard)
        let total = Double(max(1, words.map { width($0[...]) }.reduce(0, +)))
        let from = offset + Double(first) * frame, to = offset + Double(last + 1) * frame
        func time(_ place: Double, isStart: Bool) -> Double {
            guard !anchors.isEmpty else {
                let n = Int((place / total * Double(sound.count)).rounded())
                return offset + Double(isStart ? sound[min(sound.count - 1, n)] : sound[max(0, n - 1)] + 1) * frame
            }
            // At a pause one place has two times: a word ends at the earlier, the next begins at the later.
            let before = isStart ? anchors.last { $0.place <= place } : anchors.last { $0.place < place }
            let after = isStart ? anchors.first { $0.place > place } : anchors.first { $0.place >= place }
            let a = before ?? (0, min(from, after?.time ?? from)), b = after ?? (total, max(to, before?.time ?? to))
            return b.place > a.place ? a.time + (b.time - a.time) * (place - a.place) / (b.place - a.place) : a.time
        }
        var done = 0.0
        return words.map { word in
            let start = time(done, isStart: true)
            done += Double(width(word[...]))
            return SpokenWord(text: word, start: start, end: max(start, time(done, isStart: false)))
        }
    }

    /// Where the words agree with what was heard: a place in the text, by width, and its time.
    private static func anchors(_ words: [String], _ heard: [SpokenWord]) -> [(place: Double, time: Double)] {
        struct Letter { var key: Character; var start: Double; var end: Double }
        func keys(_ text: String) -> [Character] { Array(chinese(text, traditional: false).lowercased()) }
        var mine: [Letter] = [], place = 0.0
        for word in words {
            let letters = keys(word), size = Double(width(word[...]))
            // Places are shared out evenly within a word, which is exact for wide characters.
            for (n, c) in letters.enumerated() where c.isLetter || c.isNumber {
                mine.append(Letter(key: c, start: place + size * Double(n) / Double(letters.count), end: place + size * Double(n + 1) / Double(letters.count)))
            }
            // Spaces and marks around a word take no time.
            if let first = mine.lastIndex(where: { $0.start < place }).map({ $0 + 1 }) ?? (mine.isEmpty ? nil : 0), first < mine.count { mine[first].start = place; mine[mine.count - 1].end = place + size }
            place += size
        }
        let theirs = heard.flatMap { word -> [Letter] in
            let letters = keys(word.text).filter { $0.isLetter || $0.isNumber }, step = (word.end - word.start) / Double(max(1, letters.count))
            return letters.enumerated().map { Letter(key: $1, start: word.start + step * Double($0), end: word.start + step * Double($0 + 1)) }
        }
        guard !mine.isEmpty, !theirs.isEmpty else { return [] }
        // The longest common sequence.
        var length = [[Int32]](repeating: [Int32](repeating: 0, count: theirs.count + 1), count: mine.count + 1)
        for i in mine.indices.reversed() {
            for j in theirs.indices.reversed() { length[i][j] = mine[i].key == theirs[j].key ? length[i + 1][j + 1] + 1 : max(length[i + 1][j], length[i][j + 1]) }
        }
        // Too little in common: something else was heard.
        guard Int(length[0][0]) * 2 >= mine.count else { return [] }
        var i = 0, j = 0, found: [(place: Double, time: Double)] = []
        while i < mine.count, j < theirs.count {
            if mine[i].key == theirs[j].key {
                found += [(mine[i].start, theirs[j].start), (mine[i].end, theirs[j].end)]
                i += 1; j += 1
            } else if length[i + 1][j] >= length[i][j + 1] { i += 1 } else { j += 1 }
        }
        // Whisper's times now and then run backwards by a little.
        for n in found.indices.dropFirst() { found[n].time = max(found[n].time, found[n - 1].time) }
        return found
    }

    /// Makes subtitles from single words. A line ends with the sentence, at a pause, or when
    /// someone else begins to speak.
    static func lines(_ words: [SpokenWord], turns: [SpeakerTurn], offset: Double) -> [TranscriptLine] {
        /// Whoever speaks for most of it, or was closest.
        func speaker(_ start: Double, _ end: Double) -> Int {
            var time: [Int: Double] = [:]
            for turn in turns where turn.end > start && turn.start < end { time[turn.speaker, default: 0] += min(end, turn.end) - max(start, turn.start) }
            if let most = time.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }) { return most.key }
            return turns.min { distance($0, start) < distance($1, start) }?.speaker ?? 1
        }
        func distance(_ turn: SpeakerTurn, _ time: Double) -> Double { max(turn.start - time, time - turn.end, 0) }

        var sentences: [[SpokenWord]] = []
        for word in words where !word.text.isEmpty {
            if let last = sentences.last?.last, let ending = last.text.trimmingCharacters(in: .whitespaces).last,
               !("。！？!?…".contains(ending) || ending == "." && word.text.hasPrefix(" ")), word.start - last.end < 0.9 {
                sentences[sentences.count - 1].append(word)
            } else { sentences.append([word]) }
        }
        var result: [TranscriptLine] = []
        for sentence in sentences {
            // One voice for a sentence, unless the change is clear: a word alone is often misjudged.
            var parts: [(speaker: Int, words: [SpokenWord])] = []
            for word in sentence {
                let voice = speaker(word.start, word.end)
                if parts.last?.speaker == voice { parts[parts.count - 1].words.append(word) } else { parts.append((voice, [word])) }
            }
            if parts.contains(where: { $0.words.count < 3 || $0.words.last!.end - $0.words[0].start < 0.6 }) {
                parts = [(speaker(sentence[0].start, sentence.last!.end), sentence)]
            }
            for part in parts {
                let text = part.words.map(\.text).joined()
                var rest = part.words[...]
                for piece in pieces(text[...]) {
                    var taken: [SpokenWord] = [], count = 0
                    while let word = rest.first, count < piece.count { taken.append(word); count += word.text.count; rest = rest.dropFirst() }
                    guard let first = taken.first, let last = taken.last else { continue }
                    let line = tidied(taken.map(\.text).joined())
                    guard !line.isEmpty else { continue }
                    result.append(TranscriptLine(start: offset + first.start, end: offset + max(last.end, first.start + 0.3), speaker: "Speaker \(part.speaker)", text: line))
                }
            }
        }
        // When there is nothing to hear, the model sometimes repeats itself.
        return result.enumerated().filter { n, line in n < 3 || !(1...3).allSatisfy { result[n - $0].text == line.text } }.map(\.element)
    }

    /// Whisper writes Chinese with the punctuation marks of English.
    static func tidied(_ text: String) -> String {
        let marks: [Character: Character] = [",": "，", "?": "？", "!": "！", ":": "：", ";": "；"]
        var out = Array(text.trimmingCharacters(in: .whitespacesAndNewlines))
        func isWide(_ c: Character) -> Bool { c.unicodeScalars.first.map { (0x3040...0x30FF).contains($0.value) || (0x3400...0x9FFF).contains($0.value) } ?? false }
        for n in out.indices.dropFirst() where isWide(out[n - 1]) { if let mark = marks[out[n]] { out[n] = mark } }
        return String(out)
    }

    /// The model mixes simplified and traditional characters.
    static func chinese(_ text: String, traditional: Bool) -> String {
        text.applyingTransform(StringTransform(traditional ? "Hans-Hant" : "Hant-Hans"), reverse: false) ?? text
    }

    private static let connectors: Set<String> = ["and", "but", "or", "so", "because", "which", "that", "when", "while", "where", "who", "if", "then", "to", "for", "with", "y", "pero", "porque", "que", "cuando"]

    private static func pieces(_ text: Substring) -> [Substring] {
        let total = width(text)
        guard total > maxWidth else { return [text] }
        // Where words begin. Also finds words in Chinese and Japanese, which have no spaces.
        var starts: [String.Index] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) { _, range, _, _ in starts.append(range.lowerBound) }
        var best: (index: String.Index, score: Double)?
        for index in starts.dropFirst() {
            // Quotes and brackets that open before a word stay with it.
            var cut = index
            while cut > text.startIndex, "\"'“‘「『（(《[".contains(text[text.index(before: cut)]) { cut = text.index(before: cut) }
            guard cut > text.startIndex else { continue }
            let before = text[..<cut]
            guard let last = before.last(where: { !$0.isWhitespace && !"\"'”’」』）)》]".contains($0) }) else { continue }
            let word = text[index...].prefix { $0.isLetter }.lowercased()
            let penalty = ".!?。！？…".contains(last) ? 0 : ",;:，；：、—".contains(last) ? 0.08 : connectors.contains(word) ? 0.2 : 0.32
            let score = abs(Double(width(before)) / Double(total) - 0.5) + penalty
            if best == nil || score < best!.score { best = (cut, score) }
        }
        guard let best else { return [text] }
        return pieces(text[..<best.index]) + pieces(text[best.index...])
    }

    /// The model only reports start times. Each line lasts until the next one, but no longer
    /// than it plausibly takes to say, so captions do not linger through silence.
    static func withEndTimes(_ lines: [TranscriptLine], duration: Double) -> [TranscriptLine] {
        var result = lines.sorted { $0.start < $1.start }
        for i in result.indices {
            let reading = min(max(1.5, Double(result[i].text.count) * 0.32), 9)
            let next = result[(i + 1)...].first { $0.start > result[i].start }?.start
            let limit = next ?? (duration > result[i].start ? duration : result[i].start + reading)
            result[i].end = min(limit, result[i].start + reading)
        }
        return result
    }

    static func line(at time: Double, in lines: [TranscriptLine]) -> TranscriptLine? {
        index(at: time, in: lines).map { lines[$0] }.flatMap { time < $0.end ? $0 : nil }
    }

    /// Last line that starts at or before `time` (binary search, called several times a second).
    static func index(at time: Double, in lines: [TranscriptLine]) -> Int? {
        var low = 0, high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].start <= time + 0.05 { low = mid + 1 } else { high = mid }
        }
        return low > 0 ? low - 1 : nil
    }

    static func export(_ lines: [TranscriptLine], as format: Format, speakers: Bool, content: Content = .original) -> String {
        let named = speakers && Set(lines.map(\.speaker)).count > 1
        func text(_ l: TranscriptLine) -> String { (named ? "\(l.speaker): " : "") + content.text(l) }
        switch format {
        case .srt:
            return lines.enumerated().map { i, l in
                "\(i + 1)\n\(Timecode.subtitle(l.start, separator: ",")) --> \(Timecode.subtitle(l.end, separator: ","))\n\(text(l))\n"
            }.joined(separator: "\n")
        case .vtt:
            return "WEBVTT\n\n" + lines.map { l in
                let safe = text(l).replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                return "\(Timecode.subtitle(l.start, separator: ".")) --> \(Timecode.subtitle(l.end, separator: "."))\n\(safe)\n"
            }.joined(separator: "\n")
        case .txt:
            return lines.map { "[\(Timecode.string($0.start))] \(text($0))" }.joined(separator: "\n") + "\n"
        }
    }
}
