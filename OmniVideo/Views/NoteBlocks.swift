import SwiftUI

/// A still, diagram or snippet placed in the text of a section, written `![caption](t7540)` on a
/// line of its own. Lines that follow each other directly stand side by side.
struct Placed: Equatable, Hashable, Sendable {
    /// Last part of a frame's id, or "diagram:" / "snippet:" and the beginning of an id.
    var ref: String
    var caption = ""
    /// Beside the text that follows instead of above it.
    var isSide = false

    init(ref: String, caption: String = "", isSide: Bool = false) { (self.ref, self.caption, self.isSide) = (ref, caption, isSide) }

    init?(_ line: some StringProtocol) {
        guard let match = String(line).trimmingCharacters(in: .whitespaces).wholeMatch(of: /!\[(.*)\]\(([^()\s\/]+)(?:\s+(side))?\)/) else { return nil }
        (ref, caption, isSide) = (String(match.2), String(match.1), match.3 != nil)
    }

    var line: String { "![\(caption)](\(ref)\(isSide ? " side" : ""))" }
    var isStill: Bool { !ref.contains(":") }

    /// "1803 | Louisiana is bought" has a title.
    var parts: (title: String, text: String) {
        guard let bar = caption.firstIndex(of: "|") else { return ("", caption) }
        return (caption[..<bar].trimmingCharacters(in: .whitespaces), caption[caption.index(after: bar)...].trimmingCharacters(in: .whitespaces))
    }

    static func all(in text: String) -> [Placed] { text.split(separator: "\n").compactMap { Placed($0) } }

    static func ref(_ frameID: String) -> String { frameID.split(separator: "/").last.map(String.init) ?? frameID }
}

extension Diagram { var ref: String { "diagram:" + id.prefix(8) } }
extension Snippet { var ref: String { "snippet:" + id.prefix(8) } }

extension NoteSection {
    /// The text without what only matters for the layout, for searching and as material for the AI.
    var plainBody: String { Self.plain(body) }

    static func plain(_ body: String) -> String {
        body.components(separatedBy: "\n").compactMap { line in
            if let placed = Placed(line) { return placed.caption.isEmpty ? nil : placed.caption }
            return Marker.plain(line.replacing(/^\s*>\s*\[!(.*?)\]\s*/) { $0.1 + " " })
        }.joined(separator: "\n")
    }

    /// Puts a diagram, still or snippet in front of a line of the text, or moves it there. Only between blocks,
    /// never into the middle of one.
    mutating func place(_ ref: String, at line: Int, caption: String = "") {
        // Notes by earlier versions show their stills above the text. Once the text places
        // something, it has to say so itself.
        let above = isLaidOut ? [] : unplaced.frameIDs.map(Placed.ref).filter { $0 != ref }
        var lines = body.components(separatedBy: "\n"), at = NoteRow.stops(body).first { $0 >= line } ?? NoteRow.end(body)
        let old = lines.firstIndex { Placed($0)?.ref == ref }
        var placed = Placed(ref: ref, caption: caption)
        if let old {
            placed = Placed(lines[old]) ?? placed
            let gone = Self.gone(old, lines)
            lines.removeSubrange(gone)
            if old < at { at = max(old, at - gone.count) }
        }
        // On its own: lines that follow each other directly would stand side by side.
        func trimmed(_ part: ArraySlice<String>) -> String { part.joined(separator: "\n").trimmingCharacters(in: .newlines) }
        body = [trimmed(lines[..<at]), placed.line, trimmed(lines[at...])].filter { !$0.isEmpty }.joined(separator: "\n\n")
        if let first = above.first {
            body = ([Placed(ref: first).line, above.dropFirst().map { Placed(ref: $0).line }.joined(separator: "\n"), body]).filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
    }

    /// A line that is taken out, with one of the empty lines around it.
    private static func gone(_ n: Int, _ lines: [String]) -> ClosedRange<Int> {
        let isBlank = { (n: Int) in lines.indices.contains(n) && lines[n].trimmingCharacters(in: .whitespaces).isEmpty }
        return isBlank(n - 1) && isBlank(n + 1) ? n...n + 1 : n...n
    }

    /// Whether the text says where pictures go. Notes by earlier versions do not.
    var isLaidOut: Bool { !Placed.all(in: body).isEmpty }

    /// What belongs to the section but has no place in the text.
    var unplaced: (frameIDs: [String], diagrams: [Diagram], snippets: [Snippet]) {
        let refs = Set(Placed.all(in: body).map(\.ref))
        return (frameIDs.filter { !refs.contains(Placed.ref($0)) }, (diagrams ?? []).filter { !refs.contains($0.ref) }, snippets.filter { !refs.contains($0.ref) })
    }
}

// MARK: - Drawing

struct NoteStyle {
    var size: CGFloat
    var ink: Color, muted: Color, line: Color, fill: Color
    /// Notes may open with a large sentence; in answers "##" is only a heading.
    var hasLeads = false
    var isPrint = false
    /// What is pointed out in the stills, by their name in the text.
    var marks: [String: [StillMark]] = [:]

    static func screen(_ size: CGFloat) -> NoteStyle { .init(size: size, ink: Theme.ink, muted: Theme.muted, line: Theme.line, fill: Theme.canvas) }
    static let print = NoteStyle(size: 11, ink: .black, muted: Color(white: 0.4), line: Color(white: 0.8), fill: Color(white: 0.95), hasLeads: true, isPrint: true)
}

/// Draws one still, diagram or snippet. Nil when it no longer exists.
typealias DrawPlaced = (Placed) -> AnyView?

/// One step of the way down the page.
enum NoteRow {
    case block(MarkdownText.Block)
    case side(Placed, [MarkdownText.Block])

    /// `exists` leaves out what was deleted, so that it does not leave a hole.
    static func rows(_ text: String, exists: (Placed) -> Bool) -> [NoteRow] {
        var blocks = MarkdownText.blocks(text).compactMap { block -> MarkdownText.Block? in
            guard case .placed(let list) = block else { return block }
            let left = list.filter(exists)
            return left.isEmpty ? nil : .placed(left)
        }
        var rows: [NoteRow] = [], i = 0
        while i < blocks.count {
            defer { i += 1 }
            guard case .placed(let list) = blocks[i], list.count == 1, list[0].isSide else { rows.append(.block(blocks[i])); continue }
            // As much text as is about as high as the picture.
            var beside: [MarkdownText.Block] = [], length = 0.0
            while i + 1 < blocks.count, length < 130, let count = blocks[i + 1].lengthBeside {
                i += 1
                if case .paragraph(let text) = blocks[i], length + count > 190, let cut = split(text, at: 170 - length) {
                    beside.append(.paragraph(cut.0))
                    blocks[i] = .paragraph(cut.1)
                    i -= 1
                    break
                }
                beside.append(blocks[i])
                length += count
            }
            rows.append(beside.isEmpty ? .block(.placed(list)) : .side(list[0], beside))
        }
        return rows
    }

    /// The lines something can be put in front of, and the end. Not between a picture and the
    /// text beside it, which would part them.
    static func stops(_ text: String) -> [Int] {
        var wasSide = false
        let lines = MarkdownText.located(text).compactMap { block, line, _ -> Int? in
            defer { if case .placed(let list) = block, list.count == 1, list[0].isSide { wasSide = true } else { wasSide = false } }
            return wasSide ? nil : line
        }
        return lines.isEmpty ? [] : lines + [end(text)]
    }

    static func end(_ text: String) -> Int { text.components(separatedBy: "\n").count }
}

extension NoteRow {
    /// After the last sentence that ends before `limit`. Bold text is not torn apart.
    static func split(_ text: String, at limit: Double) -> (String, String)? {
        var length = 0.0, stars = 0, cut: String.Index?
        let marked = Marker.ranges(text)
        for i in text.indices {
            let c = text[i], next = text.index(after: i)
            length += MarkdownText.width(c)
            if length > limit { break }
            if c == "*" { stars += 1 }
            guard stars % 4 == 0, next < text.endIndex, !marked.contains(where: { $0.contains(i) }) else { continue }
            if "。！？".contains(c), !"”’」』）*".contains(text[next]) { cut = next }
            else if ".!?".contains(c), text[next] == " " { cut = next }
        }
        guard let cut, length > limit else { return nil }
        return (String(text[..<cut]), text[cut...].trimmingCharacters(in: .whitespaces))
    }
}

struct NoteRowView: View {
    let row: NoteRow
    let style: NoteStyle
    var draw: DrawPlaced?

    var body: some View {
        switch row {
        case .block(let block): BlockView(block: block, style: style, draw: draw)
        case .side(let placed, let blocks):
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: style.size * 0.55) {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in BlockView(block: block, style: style, draw: draw) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                PlacedView(placed: placed, style: style, draw: draw).frame(maxWidth: 214)
            }
        }
    }
}

private struct PlacedView: View {
    let placed: Placed
    let style: NoteStyle
    let draw: DrawPlaced?

    var body: some View {
        if let view = draw?(placed) {
            VStack(alignment: .leading, spacing: 4) {
                view
                if placed.isStill {
                    let parts = placed.parts
                    if !parts.title.isEmpty { Text(parts.title).font(.system(size: style.size, weight: .semibold)).foregroundStyle(style.ink).padding(.top, 2) }
                    if !parts.text.isEmpty { Text(parts.text).font(.system(size: style.size - 1.5)).lineSpacing(style.size * 0.2).foregroundStyle(style.muted) }
                    MarkLegend(marks: style.marks[placed.ref] ?? [], size: style.size - 1.5, ink: style.ink)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// What the numbers in a still stand for.
struct MarkLegend: View {
    let marks: [StillMark]
    let size: CGFloat
    let ink: Color

    var body: some View {
        ForEach(Array(marks.enumerated()), id: \.offset) { n, mark in
            if !mark.text.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(n + 1)").font(.system(size: size - 2, weight: .bold)).foregroundStyle(.black)
                        .frame(width: size + 3, height: size + 3).background(Color(cgColor: MarkedStill.color), in: .circle)
                    Text(mark.text).font(.system(size: size)).lineSpacing(size * 0.2).foregroundStyle(ink)
                }
            }
        }
    }
}

struct BlockView: View {
    let block: MarkdownText.Block
    let style: NoteStyle
    var draw: DrawPlaced?

    private func text(_ s: String, size: CGFloat? = nil, _ weight: Font.Weight = .regular, spacing: CGFloat = 0) -> some View {
        Text(MarkdownText.shown(s)).font(.system(size: size ?? style.size, weight: weight)).lineSpacing(spacing).foregroundStyle(style.ink)
    }

    @ViewBuilder var body: some View {
        let size = style.size
        switch block {
        case .paragraph(let s): text(s, spacing: size * 0.38)
        case .heading(let s, let level):
            if style.hasLeads, level <= 2 { text(s, size: size * 1.45, .semibold, spacing: size * 0.25).padding(.vertical, 2) }
            else { text(s, size: size + 1, .semibold).padding(.top, 4) }
        case .bullet(let mark, let s):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(mark).font(.system(size: size)).foregroundStyle(style.muted).monospacedDigit()
                text(s, spacing: size * 0.34)
            }
        case .quote(let s):
            text(s, spacing: size * 0.45).padding(.leading, 13).padding(.vertical, 1)
                .overlay(alignment: .leading) { Rectangle().fill(style.line).frame(width: 2) }
        case .callout(let title, let s):
            VStack(alignment: .leading, spacing: 4) {
                if !title.isEmpty { Text(MarkdownText.inline(title)).font(.system(size: size - 1.5, weight: .semibold)).foregroundStyle(style.muted) }
                if !s.isEmpty { text(s, spacing: size * 0.38) }
            }
            .padding(.horizontal, 14).padding(.vertical, 11).frame(maxWidth: .infinity, alignment: .leading)
            .background(style.fill, in: .rect(cornerRadius: Theme.radius))
        case .code(let s):
            Text(s).font(.system(size: size - 1.5, design: .monospaced)).foregroundStyle(style.ink).padding(10)
                .frame(maxWidth: .infinity, alignment: .leading).background(style.fill, in: .rect(cornerRadius: 6))
        case .table(let rows): table(rows)
        case .placed(let list):
            if list.count == 1 { PlacedView(placed: list[0], style: style, draw: draw) } else { gallery(list) }
        }
    }

    private func gallery(_ list: [Placed]) -> some View {
        let columns = list.count == 2 || list.count == 4 ? 2 : 3
        return VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(stride(from: 0, to: list.count, by: columns)), id: \.self) { first in
                HStack(alignment: .top, spacing: 14) {
                    ForEach(first..<first + columns, id: \.self) { i in
                        Group { if i < list.count { PlacedView(placed: list[i], style: style, draw: draw) } else { Color.clear.frame(height: 1) } }
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                }
            }
        }
    }

    private func table(_ rows: [[String]]) -> some View {
        let count = rows.map(\.count).max() ?? 0
        // Wide enough for what is in them: a column of years leaves its room to the text.
        let widths = (0..<count).map { n in min(max(rows.compactMap { n < $0.count ? $0[n].reduce(0) { $0 + MarkdownText.width($1) } : nil }.max() ?? 0, 5), 24) + 1 }
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { n, row in
                Columns(shares: widths, spacing: 14) {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                        text(cell, size: style.size - 0.5, n == 0 ? .semibold : .regular, spacing: style.size * 0.25)
                            .fixedSize(horizontal: false, vertical: true).padding(.vertical, 7)
                    }
                }
                Rectangle().fill(style.line).frame(height: 1)
            }
        }
    }
}

/// Columns in given proportions, the same in every row.
private struct Columns: Layout {
    let shares: [Double]
    let spacing: CGFloat

    private func widths(_ width: CGFloat) -> [CGFloat] {
        let room = max(0, width - spacing * CGFloat(shares.count - 1)), all = shares.reduce(0, +)
        return shares.map { room * $0 / max(all, 1) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 480, height: 0)).width
        let height = zip(subviews, widths(width)).map { $0.sizeThatFits(ProposedViewSize(width: $1, height: nil)).height }.max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (view, width) in zip(subviews, widths(bounds.width)) {
            view.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: width, height: nil))
            x += width + spacing
        }
    }
}
