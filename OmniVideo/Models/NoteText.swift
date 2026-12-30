import Foundation

extension [MarkdownText.Block] {
    /// Written down as Markdown. Items of a list follow each other directly, everything else is set
    /// apart by an empty line.
    var source: String {
        var result = "", before: Character?
        for block in self {
            let text = block.source
            if text.isEmpty { continue }
            // A list that starts again is one of its own.
            let list: Character? = if case .bullet(let mark, _) = block { mark == "•" ? "•" : mark == "1." ? "0" : "1" } else { nil }
            if !result.isEmpty { result += list == "•" && before == "•" || list == "1" && (before == "0" || before == "1") ? "\n" : "\n\n" }
            result += text
            before = list
        }
        return result
    }
}

extension MarkdownText.Block {
    var source: String {
        func flat(_ s: String) -> String { s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces) }
        /// An empty line would end the block.
        func full(_ s: String) -> [String] { s.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty } }
        switch self {
        case .paragraph(let s): return full(s).joined(separator: "\n")
        case .heading(let s, let level): return String(repeating: "#", count: max(1, level)) + " " + flat(s)
        case .bullet(let mark, let s): return (mark == "•" ? "-" : mark) + " " + flat(s)
        case .quote(let s): return full(s).map { "> " + $0 }.joined(separator: "\n")
        case .callout(let title, let s):
            let lines = full(s)
            return (["> [!\(flat(title))] \(lines.first ?? "")"] + lines.dropFirst().map { "> " + $0 }).joined(separator: "\n")
        case .code(let s): return "```\n\(s)\n```"
        case .table(let rows):
            func line(_ cells: [String]) -> String { "| " + cells.map { flat($0).replacingOccurrences(of: "|", with: "｜") }.joined(separator: " | ") + " |" }
            guard let head = rows.first else { return "" }
            return ([line(head), "|" + String(repeating: " --- |", count: head.count)] + rows.dropFirst().map(line)).joined(separator: "\n")
        case .placed(let list): return list.map(\.line).joined(separator: "\n")
        }
    }
}
