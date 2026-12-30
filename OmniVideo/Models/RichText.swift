import Foundation

/// The marks inside a line of Markdown as pieces of text with a style, and back.
enum RichText {
    struct Style: Equatable { var bold = false, italic = false, code = false, link: String?, marker: String? }

    static func runs(_ markdown: String) -> [(text: String, style: Style)] {
        let text = MarkdownText.inline(markdown)
        return text.runs.map { run in
            let intent = run.inlinePresentationIntent ?? []
            return (String(text[run.range].characters), Style(bold: intent.contains(.stronglyEmphasized), italic: intent.contains(.emphasized),
                                                              code: intent.contains(.code), link: run.link?.absoluteString, marker: run[Marker.Key.self]))
        }
    }

    static func markdown(_ runs: [(text: String, style: Style)]) -> String {
        let plain = runs.map(\.text).joined()
        let simple = join(runs, escaping: false)
        // Characters that would be taken for marks are only escaped where they are.
        return String(MarkdownText.inline(simple).characters) == plain ? simple : join(runs, escaping: true)
    }

    /// What is marked stands around everything else.
    private static func join(_ runs: [(text: String, style: Style)], escaping: Bool) -> String {
        var out = "", i = 0
        while i < runs.count {
            let marker = runs[i].style.marker, end = runs[i...].firstIndex { $0.style.marker != marker } ?? runs.count
            let words = write(Array(runs[i..<end]), escaping: escaping)
            out += marker.flatMap { words.isEmpty ? nil : Marker.written(words, $0) } ?? words
            i = end
        }
        return out
    }

    private static func write(_ runs: [(text: String, style: Style)], escaping: Bool) -> String {
        var letters = runs.flatMap { run in run.text.map { (c: $0, style: run.style) } }
        // Marks do not work next to spaces, so these stay outside.
        for part in [\Style.bold, \Style.italic] {
            var i = 0
            while i < letters.count {
                guard letters[i].style[keyPath: part] else { i += 1; continue }
                var end = i
                while end < letters.count, letters[end].style[keyPath: part] { end += 1 }
                var a = i, b = end
                while a < b, letters[a].c.isWhitespace { letters[a].style[keyPath: part] = false; a += 1 }
                while b > a, letters[b - 1].c.isWhitespace { letters[b - 1].style[keyPath: part] = false; b -= 1 }
                i = end
            }
        }
        var out = "", open: [String] = [], i = 0
        while i < letters.count {
            let style = letters[i].style
            var end = i
            while end < letters.count, letters[end].style == style { end += 1 }
            let wanted = (style.bold ? ["**"] : []) + (style.italic ? ["*"] : [])
            while let last = open.last, !open.allSatisfy(wanted.contains) { out += last; open.removeLast() }
            for mark in wanted where !open.contains(mark) { out += mark; open.append(mark) }
            var text = String(letters[i..<end].map(\.c))
            if style.code { text = "`\(text)`" } else if escaping { text = text.replacing(/[\\*_`\[\]<~]/) { "\\" + $0.0 } }
            out += style.link.map { "[\(text)](\($0))" } ?? text
            i = end
        }
        return out + open.reversed().joined()
    }
}
