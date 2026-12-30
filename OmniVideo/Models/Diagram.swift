import Foundation

/// A picture of how things relate, drawn by the app from structured data, so it stays sharp,
/// editable and searchable.
struct Diagram: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
        case mindmap, timeline, flow, comparison, bars
        var id: String { rawValue }
        var title: String {
            switch self {
            case .mindmap: L("思维导图")
            case .timeline: L("时间线")
            case .flow: L("流程图")
            case .comparison: L("对比表")
            case .bars: L("柱状图")
            }
        }
        var symbol: String {
            switch self {
            case .mindmap: "point.3.connected.trianglepath.dotted"
            case .timeline: "calendar.day.timeline.left"
            case .flow: "arrow.triangle.branch"
            case .comparison: "tablecells"
            case .bars: "chart.bar.xaxis"
            }
        }
    }

    struct Item: Codable, Hashable, Identifiable, Sendable {
        var id: String
        /// The item this one hangs from, or "" at the top. Mind maps and flows only.
        var parent = ""
        var label: String
        var detail = ""
        /// Date on a timeline, wording on an arrow, or the value of a bar.
        var mark = ""
        /// Moment in the video.
        var time: Double?
    }

    var id = UUID().uuidString
    var kind: Kind
    var title: String
    var items: [Item] = []
    var columns: [String] = []
    var rows: [[String]] = []

    func children(of id: String) -> [Item] { items.filter { $0.parent == id } }
    var roots: [Item] { children(of: "") }

    /// Repairs what can be repaired, or returns nil when there is nothing sensible to draw.
    func cleaned() -> Diagram? {
        var result = self
        result.items = items.filter { !$0.label.isEmpty }
        switch kind {
        case .mindmap, .flow:
            var seen = Set<String>()
            result.items = result.items.filter { seen.insert($0.id).inserted }
            guard let first = result.items.first else { return nil }
            var known = Set<String>()
            for i in result.items.indices {
                // Parents come first, which also rules out loops.
                if !known.contains(result.items[i].parent) {
                    result.items[i].parent = i == 0 ? "" : kind == .flow ? result.items[i - 1].id : first.id
                }
                known.insert(result.items[i].id)
            }
            return result.items.count >= (kind == .flow ? 2 : 3) ? result : nil
        case .timeline: return result.items.count >= 2 ? result : nil
        case .bars:
            return result.items.count >= 2 && result.items.allSatisfy({ Self.number($0.mark) != nil }) ? result : nil
        case .comparison:
            let width = columns.count
            result.rows = rows.filter { $0.contains { !$0.isEmpty } }.map { Array(($0 + Array(repeating: "", count: width)).prefix(width)) }
            return width >= 2 && !result.rows.isEmpty ? result : nil
        }
    }

    /// The size of a value as written, such as "1,200", "18%", "7 million" or "3.5万".
    static func number(_ text: String) -> Double? {
        let plain = text.replacingOccurrences(of: #"(?<=\d)[,，](?=\d{3})"#, with: "", options: .regularExpression).lowercased()
        // Not \d, which also matches 万.
        guard let match = plain.firstMatch(of: /([0-9]+(?:\.[0-9]+)?)\s*([a-z]+|[十百千万亿萬億]+)?/), let value = Double(match.1) else { return nil }
        let units: [String: Double] = [
            "thousand": 1e3, "k": 1e3, "million": 1e6, "m": 1e6, "mn": 1e6, "billion": 1e9, "bn": 1e9, "b": 1e9, "trillion": 1e12,
            "mil": 1e3, "millones": 1e6, "millón": 1e6, "十": 10, "百": 100, "千": 1e3, "万": 1e4, "萬": 1e4, "十万": 1e5, "百万": 1e6, "百萬": 1e6, "千万": 1e7,
            "亿": 1e8, "億": 1e8, "万亿": 1e12,
        ]
        return value * (match.2.flatMap { units[String($0)] } ?? 1)
    }

    // MARK: Markdown

    /// Mermaid where it is widely supported, otherwise a table.
    var markdown: String {
        func safe(_ s: String) -> String { s.replacingOccurrences(of: "\"", with: "#quot;").replacingOccurrences(of: "\n", with: " ") }
        func row(_ cells: [String]) -> String { "| " + cells.map { $0.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ") }.joined(separator: " | ") + " |" }
        func table(_ head: [String], _ body: [[String]]) -> String {
            ([row(head), "|" + String(repeating: " --- |", count: head.count)] + body.map(row)).joined(separator: "\n")
        }
        let names = Dictionary(items.enumerated().map { ($1.id, "n\($0 + 1)") }, uniquingKeysWith: { a, _ in a })
        let content: String
        switch kind {
        case .mindmap:
            func branch(_ item: Item, _ depth: Int) -> [String] {
                [String(repeating: "  ", count: depth) + "\(names[item.id]!)[\"\(safe(item.label))\"]"] + children(of: item.id).flatMap { branch($0, depth + 1) }
            }
            content = "```mermaid\nmindmap\n" + roots.flatMap { branch($0, 1) }.joined(separator: "\n") + "\n```"
        case .flow:
            let nodes = items.map { "  \(names[$0.id]!)[\"\(safe($0.label))\(($0.detail.isEmpty ? "" : "<br/>" + safe($0.detail)))\"]" }
            let arrows = items.compactMap { item in names[item.parent].map { "  \($0) -->\(item.mark.isEmpty ? "" : "|\"\(safe(item.mark))\"|") \(names[item.id]!)" } }
            content = "```mermaid\nflowchart TD\n" + (nodes + arrows).joined(separator: "\n") + "\n```"
        case .timeline: content = table([L("时间"), L("事件"), L("说明")], items.map { [$0.mark, $0.label, $0.detail] })
        case .bars: content = table([L("名称"), L("数值")], items.map { [$0.label, $0.mark] })
        case .comparison: content = table(columns, rows)
        }
        return "**\(title.isEmpty ? kind.title : title)**\n\n\(content)"
    }
}
