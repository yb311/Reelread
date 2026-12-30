import Foundation

/// The notes as the document the editor works on: a tree with the names from Editor/src/schema.js.
struct Tree: Codable, Equatable, Sendable {
    enum Value: Codable, Equatable, Sendable {
        case string(String), number(Double), bool(Bool), null

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            // What is not one of these, like the widths of columns, is not used.
            self = if let b = try? value.decode(Bool.self) { .bool(b) } else if let n = try? value.decode(Double.self) { .number(n) }
                else if let s = try? value.decode(String.self) { .string(s) } else { .null }
        }

        func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .string(let s): try value.encode(s)
            case .number(let n): try value.encode(n)
            case .bool(let b): try value.encode(b)
            case .null: try value.encodeNil()
            }
        }

        init(_ time: Double?) { self = time.map { .number($0) } ?? .null }
    }

    struct Mark: Codable, Equatable, Sendable { var type: String; var attrs: [String: Value]? = nil }

    var type: String
    var attrs: [String: Value]?
    var content: [Tree]?
    var text: String?
    var marks: [Mark]?

    init(_ type: String, _ attrs: [String: Value]? = nil, _ content: [Tree] = []) { (self.type, self.attrs, self.content) = (type, attrs, content.isEmpty ? nil : content) }

    /// Text without marks.
    static func plain(_ text: String) -> [Tree] {
        if text.isEmpty { return [] }
        var tree = Tree("text")
        tree.text = text
        return [tree]
    }

    static func rich(_ markdown: String) -> [Tree] {
        var out: [Tree] = []
        for run in RichText.runs(markdown) {
            var marks: [Mark] = []
            if let comment = run.style.marker { marks.append(Mark(type: "marker", attrs: ["note": .string(comment)])) }
            if let link = run.style.link { marks.append(Mark(type: "link", attrs: ["href": .string(link)])) }
            if run.style.bold { marks.append(Mark(type: "bold")) }
            if run.style.italic { marks.append(Mark(type: "italic")) }
            if run.style.code { marks.append(Mark(type: "mono")) }
            for (n, line) in run.text.components(separatedBy: "\n").enumerated() {
                if n > 0 { out.append(Tree("br")) }
                for var tree in plain(line) { tree.marks = marks.isEmpty ? nil : marks; out.append(tree) }
            }
        }
        return out
    }

    // MARK: Reading

    var children: [Tree] { content ?? [] }
    func child(_ type: String) -> Tree? { children.first { $0.type == type } }
    func string(_ name: String) -> String? { if case .string(let s) = attrs?[name] { s } else { nil } }
    func number(_ name: String) -> Double? { if case .number(let n) = attrs?[name] { n } else { nil } }
    func bool(_ name: String) -> Bool { attrs?[name] == .bool(true) }

    var words: String { text ?? (type == "br" ? "\n" : children.map(\.words).joined()) }
    var line: String { words.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces) }

    var markdown: String {
        RichText.markdown(children.map { node in
            func has(_ mark: String) -> Bool { node.marks?.contains { $0.type == mark } == true }
            var link: String?, marker: String?
            if let mark = node.marks?.first(where: { $0.type == "marker" }) { marker = if case .string(let note) = mark.attrs?["note"] { note } else { "" } }
            if case .string(let href) = node.marks?.first(where: { $0.type == "link" })?.attrs?["href"] { link = href }
            return (node.words, .init(bold: has("bold"), italic: has("italic"), code: has("mono"), link: link, marker: marker))
        })
    }
}

// MARK: - Notes to tree

struct NoteTree {
    let itemID: String
    let frames: [String: Frame]
    /// The text in the picture at a moment, to be copied.
    var screen: (Double) -> String = { _ in "" }

    init(itemID: String, frames: [Frame], screen: @escaping (Double) -> String = { _ in "" }) {
        (self.itemID, self.screen) = (itemID, screen)
        self.frames = Dictionary(frames.map { (Placed.ref($0.id), $0) }) { a, _ in a }
    }

    func tree(_ note: Note) -> Tree {
        Tree("doc", nil, [
            Tree("overview", nil, Self.filled(blocks(note.overview, of: nil))),
            Tree("highlights", nil, note.highlights.map { Tree("highlight", ["id": .string($0.id), "time": .init($0.time)], Self.single($0.text)) }),
            Tree("tasks", nil, note.actions.map { Tree("task", ["id": .string($0.id), "time": .init($0.time), "owner": .string($0.owner), "done": .bool($0.done)], Tree.plain($0.text)) }),
            Tree("diagrams", nil, (note.diagrams ?? []).map(Self.diagram)),
        ] + note.sections.map(section))
    }

    private static func filled(_ blocks: [Tree]) -> [Tree] { blocks.isEmpty ? [Tree("paragraph")] : blocks }
    private static func single(_ text: String) -> [Tree] { Tree.rich(text.replacingOccurrences(of: "\n", with: " ")) }

    func section(_ section: NoteSection) -> Tree {
        // Notes by earlier versions, and pictures added by hand, have no place in the text.
        let left = section.unplaced
        var stills = left.frameIDs.compactMap { still(Placed(ref: Placed.ref($0)), section.marks) }
        if !section.isLaidOut, stills.count > 2 { stills = [stills[0], Tree("row", nil, Array(stills.dropFirst()))] }
        let text = blocks(section.body, of: section), below = left.snippets.map(Self.snippet) + left.diagrams.map(Self.diagram)
        let all = section.isLaidOut ? text + stills + below : stills + text + below
        return Tree("section", ["id": .string(section.id), "start": .number(section.start)], [Tree("stitle", nil, Tree.plain(section.title))] + Self.filled(all))
    }

    /// The text of a section, or of the overview.
    func blocks(_ text: String, of section: NoteSection?) -> [Tree] {
        let lines = text.components(separatedBy: "\n")
        var wasNumbered = false
        return MarkdownText.located(text).flatMap { block, line, _ -> [Tree] in
            var isNumbered = false
            defer { wasNumbered = isNumbered }
            func paragraphs(_ s: String) -> [Tree] { s.isEmpty ? [Tree("paragraph")] : s.components(separatedBy: "\n").map { Tree("paragraph", nil, Tree.rich($0)) } }
            switch block {
            case .paragraph(let s): return [Tree("paragraph", nil, Tree.rich(s))]
            case .heading(let s, let level): return [Tree("heading", ["level": .number(Double(level))], Tree.rich(s))]
            case .bullet(let mark, let s):
                let n = Int(mark.dropLast())
                isNumbered = n != nil
                let restarts = n == 1 && wasNumbered && line > 0 && lines[line - 1].trimmingCharacters(in: .whitespaces).isEmpty
                return [Tree("item", ["numbered": .bool(isNumbered), "n": .init(n.map(Double.init)), "restart": .bool(restarts)], Tree.rich(s))]
            case .quote(let s): return [Tree("quote", nil, paragraphs(s))]
            case .callout(let title, let s): return [Tree("callout", nil, [Tree("ctitle", nil, Tree.plain(title))] + paragraphs(s))]
            case .code(let s): return [Tree("code", nil, Tree.plain(s))]
            case .table(let rows): return [Self.table(rows)]
            case .placed(let list):
                let nodes = list.compactMap { object($0, in: section) }
                return nodes.count > 1 ? [Tree("row", nil, nodes)] : nodes
            }
        }
    }

    private func object(_ placed: Placed, in section: NoteSection?) -> Tree? {
        if let diagram = section?.diagrams?.first(where: { $0.ref == placed.ref }) { return Self.diagram(diagram) }
        if let snippet = section?.snippets.first(where: { $0.ref == placed.ref }) { return Self.snippet(snippet) }
        return still(placed, section?.marks)
    }

    func still(_ placed: Placed, _ marks: [String: [StillMark]]? = nil) -> Tree? {
        guard placed.isStill, let frame = frames[placed.ref] else { return nil }
        let (title, text) = placed.parts
        return Tree("still", ["id": .string(placed.ref), "time": .number(frame.time), "label": .string(screen(frame.time)), "side": .bool(placed.isSide)],
                    [Tree("ptitle", nil, Tree.plain(title)), Tree("ptext", nil, Tree.plain(text))] + (marks?[placed.ref] ?? []).map(Self.mark))
    }

    static func mark(_ mark: StillMark) -> Tree {
        Tree("pmark", ["kind": .string(mark.kind.rawValue), "x": .number(mark.x), "y": .number(mark.y), "w": .number(mark.w), "h": .number(mark.h)], Tree.plain(mark.text))
    }

    private static func snippet(_ snippet: Snippet) -> Tree {
        Tree("snippet", ["id": .string(snippet.id), "kind": .string(snippet.kind.rawValue), "detail": .string(snippet.detail)], Tree.plain(snippet.text))
    }

    private static func table(_ rows: [[String]]) -> Tree {
        Tree("table", nil, rows.map { Tree("table_row", nil, $0.map { Tree("table_cell", ["colspan": .number(1), "rowspan": .number(1), "colwidth": .null], [Tree("paragraph", nil, Tree.rich($0))]) }) })
    }

    static func diagram(_ diagram: Diagram) -> Tree {
        let isTree = diagram.kind == .mindmap || diagram.kind == .flow
        func item(_ item: Diagram.Item) -> Tree {
            let below = isTree ? diagram.children(of: item.id).map(node) : []
            return Tree("ditem", ["id": .string(item.id), "time": .init(item.time)], [
                Tree("dmark", nil, Tree.plain(item.mark)), Tree("dbox", nil, [Tree("dlabel", nil, Tree.plain(item.label)), Tree("ddetail", nil, Tree.plain(item.detail))]),
            ] + (below.isEmpty ? [] : [Tree("dchildren", nil, below)]))
        }
        func node(_ i: Diagram.Item) -> Tree { item(i) }
        let body: [Tree]
        if diagram.kind == .comparison {
            let grid = [diagram.columns] + diagram.rows, width = max(1, grid.map(\.count).max() ?? 1)
            body = [table(grid.map { $0 + Array(repeating: "", count: width - $0.count) })]
        } else {
            let items = (isTree ? diagram.roots : diagram.items).map(node)
            body = items.isEmpty ? [item(.init(id: "1", label: ""))] : items
        }
        return Tree("diagram", ["id": .string(diagram.id), "kind": .string(diagram.kind.rawValue)], [Tree("dtitle", nil, Tree.plain(diagram.title))] + body)
    }

    // MARK: - Tree to notes

    /// Parts that say the same as before stay exactly as they were written.
    func note(_ tree: Tree, before old: Note) -> Note {
        func overview(_ tree: Tree?) -> String { Self.text(tree?.children ?? []).source }
        let was = self.tree(old), wasSections = Dictionary(zip(old.sections, was.children.filter { $0.type == "section" }).map { ($0.id, ($0, $1)) }) { a, _ in a }
        func list(_ type: String, in tree: Tree) -> [Tree] { (tree.child(type)?.children ?? []).filter { !$0.line.isEmpty } }
        func highlights(_ tree: Tree) -> [Highlight] { list("highlights", in: tree).map { Highlight(id: $0.string("id") ?? UUID().uuidString, text: flat($0.markdown), time: $0.number("time")) } }
        func actions(_ tree: Tree) -> [ActionItem] {
            list("tasks", in: tree).map { ActionItem(id: $0.string("id") ?? UUID().uuidString, text: $0.line, owner: $0.string("owner") ?? "", time: $0.number("time"), done: $0.bool("done")) }
        }
        func diagrams(_ tree: Tree) -> [Diagram] { (tree.child("diagrams")?.children ?? []).compactMap(Self.diagram) }
        var note = old
        if case let new = overview(tree.child("overview")), new != overview(was.child("overview")) { note.overview = new }
        if case let new = highlights(tree), new != highlights(was) { note.highlights = new }
        if case let new = actions(tree), new != actions(was) { note.actions = new }
        if case let new = diagrams(tree), new != diagrams(was) { note.diagrams = new.isEmpty ? nil : new }
        note.sections = tree.children.filter { $0.type == "section" }.map { node in
            let id = node.string("id") ?? UUID().uuidString, before = wasSections[id]
            let new = section(node, id: id)
            guard let before else { return new }
            if new == section(before.1, id: id) { return before.0 }
            var result = new
            // In the order they had.
            let ids = Set(new.frameIDs), known = before.0.frameIDs.filter(ids.contains)
            result.frameIDs = known + new.frameIDs.filter { !known.contains($0) }
            return result
        }
        return note
    }

    private func flat(_ s: String) -> String { s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces) }

    private func section(_ tree: Tree, id: String) -> NoteSection {
        var section = NoteSection(id: id, start: tree.number("start") ?? 0, title: tree.child("stitle")?.line ?? "", body: "")
        section.body = Self.text(tree.children.filter { $0.type != "stitle" }) { node in
            switch node.type {
            case "still":
                guard let ref = node.string("id") else { return nil }
                let frame = "\(itemID)/\(ref)"
                if !section.frameIDs.contains(frame) { section.frameIDs.append(frame) }
                func words(_ part: String) -> String { (node.child(part)?.line ?? "").replacingOccurrences(of: "|", with: "｜") }
                let title = words("ptitle"), text = words("ptext")
                let marks = node.children.filter { $0.type == "pmark" }.map { mark in
                    StillMark(kind: StillMark.Kind(rawValue: mark.string("kind") ?? "") ?? .box, x: mark.number("x") ?? 0, y: mark.number("y") ?? 0, w: mark.number("w") ?? 0, h: mark.number("h") ?? 0, text: mark.line)
                }
                if !marks.isEmpty { section.marks = (section.marks ?? [:]).merging([ref: marks]) { old, _ in old } }
                return Placed(ref: ref, caption: title.isEmpty ? text : "\(title) | \(text)", isSide: node.bool("side"))
            case "snippet":
                let snippet = Snippet(id: node.string("id") ?? UUID().uuidString, kind: .init(rawValue: node.string("kind") ?? "") ?? .code, detail: node.string("detail") ?? "", text: node.words)
                section.snippets.append(snippet)
                return Placed(ref: snippet.ref)
            case "diagram":
                guard let diagram = Self.diagram(node) else { return nil }
                section.diagrams = (section.diagrams ?? []) + [diagram]
                return Placed(ref: diagram.ref)
            default: return nil
            }
        }.source
        return section
    }

    /// `place` writes down what is not text.
    static func text(_ nodes: [Tree], place: (Tree) -> Placed? = { _ in nil }) -> [MarkdownText.Block] {
        /// Numbers count on from the lowest of their list, wherever that one went.
        var numbers: [Int: Int] = [:], run: [Int] = []
        func finish() {
            let first = run.compactMap { nodes[$0].number("n").map(Int.init) }.min() ?? 1
            for (i, n) in run.enumerated() { numbers[n] = first + i }
            run = []
        }
        for (i, node) in nodes.enumerated() {
            if node.type == "item", node.bool("numbered") {
                if node.bool("restart") { finish() }
                if !node.line.isEmpty { run.append(i) }
            } else if node.type != "paragraph" || !node.line.isEmpty { finish() }
        }
        finish()
        func lines(_ node: Tree) -> String { node.children.filter { $0.type == "paragraph" }.map(\.markdown).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n") }
        return nodes.enumerated().compactMap { i, node -> MarkdownText.Block? in
            switch node.type {
            case "paragraph": node.line.isEmpty ? nil : .paragraph(literal(node.markdown))
            case "heading": node.line.isEmpty ? nil : .heading(node.markdown, Int(node.number("level") ?? 3))
            case "item": node.line.isEmpty ? nil : .bullet(numbers[i].map { "\($0)." } ?? "•", node.markdown)
            case "quote": lines(node).isEmpty ? nil : .quote(lines(node))
            case "callout": lines(node).isEmpty && node.child("ctitle")?.line.isEmpty != false ? nil : .callout(node.child("ctitle")?.line ?? "", lines(node))
            case "code": node.words.isEmpty ? nil : .code(node.words)
            case "table": grid(node, \.markdown).map { .table($0) }
            case "row":
                if case let list = node.children.compactMap(place), !list.isEmpty { .placed(list) } else { nil }
            default: place(node).map { .placed([$0]) }
            }
        }
    }

    /// Text that looks like the beginning of a list, table or heading is meant as it stands.
    static func literal(_ markdown: String) -> String {
        markdown.components(separatedBy: "\n").map { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { return line }
            if case .paragraph = MarkdownText.blocks(line).first { return line }
            return line.first?.isNumber == true ? line.replacing(/^\d+/) { $0.0 + "\\" } : line.hasPrefix("•") ? "•\u{00A0}" + line.dropFirst(2) : "\\" + line
        }.joined(separator: "\n")
    }

    /// The cells of a table, all rows equally long. Nil when nothing is in it.
    private static func grid(_ table: Tree, _ text: (Tree) -> String) -> [[String]]? {
        let rows = table.children.map { row in
            row.children.flatMap { cell in
                [cell.children.map(text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)] + Array(repeating: "", count: max(0, Int(cell.number("colspan") ?? 1) - 1))
            }
        }
        let width = rows.map(\.count).max() ?? 0
        guard rows.contains(where: { $0.contains { !$0.isEmpty } }) else { return nil }
        return rows.enumerated().filter { n, row in n == 0 || row.contains { !$0.isEmpty } }.map { $1 + Array(repeating: "", count: width - $1.count) }
    }

    static func diagram(_ tree: Tree) -> Diagram? {
        guard let kind = Diagram.Kind(rawValue: tree.string("kind") ?? "") else { return nil }
        var diagram = Diagram(id: tree.string("id") ?? UUID().uuidString, kind: kind, title: tree.child("dtitle")?.line ?? "")
        if kind == .comparison {
            guard let table = tree.child("table"), let grid = grid(table, \.line) else { return diagram }
            (diagram.columns, diagram.rows) = (grid[0], Array(grid.dropFirst()))
            return diagram
        }
        func every(_ node: Tree) -> [Tree] { node.children.flatMap { $0.type == "ditem" ? [$0] + ($0.child("dchildren").map(every) ?? []) : [] } }
        var free = (1...).lazy.map(String.init).makeIterator(), used = Set(every(tree).compactMap { $0.string("id") }), seen = Set<String>()
        func add(_ items: [Tree], parent: String) {
            for item in items where item.type == "ditem" {
                let below = item.child("dchildren")?.children ?? [], box = item.child("dbox")
                let new = Diagram.Item(id: "", parent: parent, label: box?.child("dlabel")?.line ?? "", detail: box?.child("ddetail")?.line ?? "", mark: item.child("dmark")?.line ?? "", time: item.number("time"))
                // One that nothing was written in yet.
                if new.label.isEmpty, new.detail.isEmpty, below.isEmpty, new.mark.isEmpty || kind == .bars { continue }
                var id = item.string("id") ?? ""
                if id.isEmpty || !seen.insert(id).inserted {
                    while let next = free.next() { if used.insert(next).inserted { id = next; break } }
                    seen.insert(id)
                }
                diagram.items.append(new)
                diagram.items[diagram.items.count - 1].id = id
                add(below, parent: id)
            }
        }
        add(tree.children, parent: "")
        return diagram
    }
}
