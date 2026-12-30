import SwiftUI

/// A light ground with white sheets on it, black for what matters most, and one signal colour that
/// always means "time": the playhead, timecodes and the current position. Nothing depends on what a
/// video looks like.
enum Theme {
    static let canvas = dynamic(0xECEEF0, 0x0B0E10)
    static let surface = dynamic(0xFFFFFF, 0x15191C)
    static let raised = dynamic(0xDDE1E4, 0x262C30)
    static let line = dynamic(0xDCE1E4, 0x2A3136)
    static let ink = dynamic(0x101619, 0xEEF2F4)
    static let muted = dynamic(0x56626A, 0x9AA6AD)
    /// Text and symbols on `ink`.
    static let onInk = dynamic(0xFFFFFF, 0x0B0E10)
    static let signal = dynamic(0xC93614, 0xFF7A50)
    static let good = dynamic(0x1B7F5C, 0x4CC38A)
    static let bad = dynamic(0xB3261E, 0xFF8A80)
    /// The highlighter, on text and on stills.
    static let marker = dynamic(0xFFE98A, 0x5E4E10)
    /// Lie on the canvas as well as on a sheet.
    static let soft = dynamic(0x101A20, 0xFFFFFF, alpha: (0.065, 0.075))
    static let softer = dynamic(0x101A20, 0xFFFFFF, alpha: (0.12, 0.15))
    fileprivate static let segment = dynamic(0xFFFFFF, 0x343B40)
    fileprivate static let edge = dynamic(0xFFFFFF, 0xFFFFFF, alpha: (0, 0.1))
    fileprivate static let shade = dynamic(0x101A20, 0x000000, alpha: (0.16, 0.5))
    fileprivate static let sheetShade = dynamic(0x101A20, 0x000000, alpha: (0.07, 0))

    static let speakers = [
        dynamic(0x2F6FB0, 0x7FB2E5), dynamic(0x1B7F6C, 0x5CC4AE), dynamic(0x8A6414, 0xD9B45B), dynamic(0x7A4FA3, 0xBE9AE0),
        dynamic(0xA04468, 0xE591B1), dynamic(0x4D7A24, 0x9CCB6C), dynamic(0x5B6B75, 0xA7B7C0), dynamic(0x9C5530, 0xDDA07E),
    ]

    static let radius: CGFloat = 8
    /// Sheets, the picture and panels.
    static let panel: CGFloat = 10
    /// The top of the window, where its three buttons are.
    static let header: CGFloat = 52
    static let windowButtons: CGFloat = 72

    private static func dynamic(_ light: Int, _ dark: Int, alpha: (CGFloat, CGFloat) = (1, 1)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua, hex = isDark ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: isDark ? alpha.1 : alpha.0)
        })
    }
}

extension Font {
    static let timecode = Font.system(size: 12, weight: .medium, design: .monospaced)
    static let label = Font.system(size: 13, weight: .medium)
}

extension View {
    /// A sheet of paper on the canvas.
    func sheetSurface() -> some View {
        clipShape(.rect(cornerRadius: Theme.panel))
            .background {
                RoundedRectangle(cornerRadius: Theme.panel).fill(Theme.surface)
                    .shadow(color: Theme.sheetShade, radius: 14, y: 6)
            }
            .overlay { RoundedRectangle(cornerRadius: Theme.panel).strokeBorder(Theme.edge, lineWidth: 0.5).allowsHitTesting(false) }
    }

    /// Glass, only for what floats over the content.
    func floating(radius: CGFloat = 12) -> some View {
        background {
            RoundedRectangle(cornerRadius: radius).fill(.regularMaterial)
                .overlay { RoundedRectangle(cornerRadius: radius).fill(Theme.surface.opacity(0.5)) }
                .compositingGroup().shadow(color: Theme.shade, radius: 15, y: 8)
        }
        .overlay { RoundedRectangle(cornerRadius: radius).strokeBorder(Theme.edge, lineWidth: 0.5).allowsHitTesting(false) }
    }
}

// MARK: - Buttons

/// All buttons: black for the main thing to do, soft for the rest, quiet for tools.
struct FlatButton: ButtonStyle {
    enum Kind { case main, soft, quiet }
    var kind: Kind
    var isOn = false
    var height: CGFloat = 34
    /// As wide as it is high, for a symbol.
    var isSquare = false

    func makeBody(configuration: Configuration) -> some View { Face(style: self, configuration: configuration) }

    private struct Face: View {
        let style: FlatButton
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.hidesTitles) private var hidesTitles
        @State private var hovering = false

        var body: some View {
            let isSmall = style.height < 32
            Group {
                if hidesTitles { configuration.label.labelStyle(.iconOnly).font(.system(size: 14, weight: .medium)) } else { configuration.label.labelStyle(ButtonLabel()) }
            }
                .font(.system(size: isSmall ? 12.5 : 13, weight: .medium))
                .lineLimit(1).fixedSize()
                .foregroundStyle(ink)
                .padding(.horizontal, style.isSquare ? 0 : isSmall ? 11 : 14)
                .frame(width: style.isSquare ? style.height : nil, height: style.height)
                .background(fill, in: .rect(cornerRadius: isSmall ? 6 : 8))
                .contentShape(.rect(cornerRadius: 8))
                .opacity(isEnabled ? (style.kind == .main && hovering ? 0.84 : 1) : 0.4)
                .scaleEffect(configuration.isPressed ? 0.96 : 1)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
                .onHover { hovering = $0 }
        }

        private var ink: Color {
            if style.kind == .main { return Theme.onInk }
            if configuration.role == .destructive { return Theme.bad }
            return style.kind == .soft || style.isOn || hovering ? Theme.ink : Theme.muted
        }
        private var fill: Color {
            let lit = hovering && isEnabled
            return switch style.kind {
            case .main: Theme.ink
            case .soft: lit ? Theme.softer : Theme.soft
            case .quiet: style.isOn ? Theme.softer : lit ? Theme.soft : .clear
            }
        }
    }
}

extension EnvironmentValues {
    /// Buttons with a symbol and a name only show the symbol.
    @Entry var hidesTitles = false
}

private struct ButtonLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View { HStack(spacing: 7) { configuration.icon.font(.system(size: 14, weight: .medium)); configuration.title } }
}

extension ButtonStyle where Self == FlatButton {
    static var main: FlatButton { .init(kind: .main) }
    static var soft: FlatButton { .init(kind: .soft) }
    static var quiet: FlatButton { .init(kind: .quiet) }
    static var smallSoft: FlatButton { .init(kind: .soft, height: 28) }
    static var smallQuiet: FlatButton { .init(kind: .quiet, height: 28) }
    static func flat(_ kind: FlatButton.Kind, isOn: Bool = false, height: CGFloat = 34, isSquare: Bool = false) -> FlatButton {
        .init(kind: kind, isOn: isOn, height: height, isSquare: isSquare)
    }
}

extension View {
    /// A menu that looks like the buttons beside it.
    func flatMenu(_ kind: FlatButton.Kind = .quiet, height: CGFloat = 34, isSquare: Bool = false) -> some View {
        menuStyle(.button).buttonStyle(.flat(kind, height: height, isSquare: isSquare)).menuIndicator(.hidden).fixedSize()
    }
}

/// A clickable moment in the video.
struct TimeButton: View {
    let time: Double
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(Timecode.string(time))
                .font(.timecode).lineLimit(1).fixedSize()
                .foregroundStyle(hovering ? Theme.surface : Theme.signal)
                .padding(.horizontal, 7).frame(height: 21)
                .background(Theme.signal.opacity(hovering ? 1 : 0.1), in: .rect(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(L("跳到这里"))
        .accessibilityLabel(L("跳到 %@", Timecode.string(time)))
    }
}

struct IconButton: View {
    let symbol: String
    let title: String
    /// Below 13 the button is small as well.
    var size: CGFloat = 15
    /// Text beside the symbol.
    var label: String?
    var kind = FlatButton.Kind.quiet
    var isOn = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: symbol).font(.system(size: size, weight: .medium))
                if let label { Text(label) }
            }
        }
        .buttonStyle(.flat(kind, isOn: isOn, height: size < 13 ? 26 : 34, isSquare: label == nil))
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Chooses one of a few things that are shown in the same place.
struct Segments<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(value: Value, title: String)]

    init(_ title: String, selection: Binding<Value>, _ options: [(value: Value, title: String)]) {
        (self.title, _selection, self.options) = (title, selection, options)
    }

    var body: some View {
        // Closer together where there is little room.
        ViewThatFits(in: .horizontal) {
            row(14)
            row(8)
        }
    }

    private func row(_ padding: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                Segment(title: option.title, padding: padding, isOn: option.value == selection) { selection = option.value }
            }
        }
        .padding(3)
        .background(Theme.soft, in: .rect(cornerRadius: 9))
        .fixedSize()
        .accessibilityElement(children: .contain).accessibilityLabel(title)
    }

    private struct Segment: View {
        let title: String
        let padding: CGFloat
        let isOn: Bool
        let action: () -> Void
        @State private var hovering = false

        var body: some View {
            Button(action: action) {
                Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    .foregroundStyle(isOn || hovering ? Theme.ink : Theme.muted)
                    .padding(.horizontal, padding).frame(height: 30)
                    .background { if isOn { RoundedRectangle(cornerRadius: 6).fill(Theme.segment).shadow(color: .black.opacity(0.14), radius: 1.5, y: 1) } }
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .accessibilityAddTraits(isOn ? .isSelected : [])
        }
    }
}

/// The gap between two sheets, which can be dragged.
struct SplitHandle: View {
    var width: CGFloat = 20
    /// The size of what it changes when the drag began, and how far it has gone since.
    let size: CGFloat
    let change: (CGFloat) -> Void
    @State private var start: CGFloat?
    @State private var hovering = false

    var body: some View {
        Color.clear.frame(width: width).contentShape(.rect)
            .overlay { Capsule().fill(Theme.softer).frame(width: 4, height: 44).opacity(hovering || start != nil ? 1 : 0) }
            .pointerStyle(.columnResize)
            .onHover { hovering = $0 }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    if start == nil { start = size }
                    change(start! + drag.translation.width)
                }
                .onEnded { _ in start = nil })
            .accessibilityHidden(true)
    }
}

struct Tag: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Theme.muted)
            .padding(.horizontal, 7).padding(.vertical, 2.5)
            .background(Theme.soft, in: .rect(cornerRadius: 5))
    }
}

struct EmptyHint: View {
    let symbol: String
    let title: String
    var detail = ""
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 26, weight: .light)).foregroundStyle(Theme.muted)
            Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ink)
            if !detail.isEmpty {
                Text(detail).font(.system(size: 12.5)).foregroundStyle(Theme.muted).multilineTextAlignment(.center).frame(maxWidth: 320)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(24)
    }
}

// MARK: - Stills

@MainActor
private let imageCache: NSCache<NSString, NSImage> = {
    let cache = NSCache<NSString, NSImage>()
    cache.totalCostLimit = 200 << 20
    return cache
}()

/// A still from disk, decoded off the main thread at the size it is shown.
struct StillImage: View {
    let url: URL
    var pixels = 480
    var fill = true
    @State private var image: NSImage?

    private var key: NSString { "\(url.path)#\(pixels)" as NSString }

    var body: some View {
        let shown = image ?? imageCache.object(forKey: key)
        ZStack {
            Theme.raised
            if let shown {
                Image(nsImage: shown).resizable().aspectRatio(contentMode: fill ? .fill : .fit)
            }
        }
        .task(id: key) {
            if let cached = imageCache.object(forKey: key) { image = cached; return }
            let (url, pixels) = (url, pixels)
            guard let decoded = await Task.detached(operation: { MediaTools.thumbnail(url, maxPixels: pixels) }).value, !Task.isCancelled else { return }
            let result = NSImage(cgImage: decoded, size: NSSize(width: decoded.width, height: decoded.height))
            imageCache.setObject(result, forKey: key, cost: decoded.width * decoded.height * 4)
            image = result
        }
    }
}

// MARK: - Markdown

/// Notes and answers use simple Markdown: paragraphs, bullets, headings, quotes, bold and links.
struct MarkdownText: View {
    let text: String
    var size: CGFloat = 14

    enum Block: Equatable {
        case paragraph(String), bullet(String, String), heading(String, Int), quote(String), callout(String, String), code(String), table([[String]])
        /// Stills, diagrams and snippets next to each other.
        case placed([Placed])

        /// How much text this is beside a picture, in Chinese characters, or nil if it does not go there.
        var lengthBeside: Double? {
            switch self {
            case .paragraph(let s), .quote(let s): s.reduce(0) { $0 + MarkdownText.width($1) }
            case .bullet(_, let s): s.reduce(12) { $0 + MarkdownText.width($1) }
            default: nil
            }
        }
    }

    static func blocks(_ text: String) -> [Block] { located(text).map(\.block) }

    /// Each block with the line of the text it begins on and the one after its last.
    static func located(_ text: String) -> [(block: Block, line: Int, end: Int)] {
        var blocks: [Block] = [], paragraph: [String] = [], code: [String]?
        /// Where each block began, and the paragraph or code that is still open.
        var starts: [Int] = [], open = 0
        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))); starts.append(open); paragraph = [] }
        }
        func close(_ lines: [String]) { blocks.append(.code(lines.joined(separator: "\n"))); starts.append(open); code = nil }
        /// A line directly below one of the same kind belongs to it.
        var wasPlaced = false, wasQuote = false, wasTable = false
        for (n, raw) in text.components(separatedBy: "\n").enumerated() {
            defer { if starts.count < blocks.count { starts.append(n) } }
            let line = raw.trimmingCharacters(in: .whitespaces)
            let (followsPlaced, followsQuote, followsTable) = (wasPlaced, wasQuote, wasTable)
            (wasPlaced, wasQuote, wasTable) = (false, false, false)
            if line.hasPrefix("```") {
                if let lines = code { close(lines) } else { flush(); (code, open) = ([], n) }
            } else if code != nil {
                code?.append(raw)
            } else if line.isEmpty {
                flush()
            } else if let placed = Placed(line) {
                flush()
                wasPlaced = true
                // Several in a row are a row, also if one of them was meant to stand beside text.
                if followsPlaced, case .placed(let list) = blocks.last { blocks[blocks.count - 1] = .placed(list + [placed]) }
                else { blocks.append(.placed([placed])) }
            } else if line.hasPrefix("|"), line.dropFirst().contains("|") {
                flush()
                wasTable = true
                let cells = line.trimmingCharacters(in: CharacterSet(charactersIn: "| ")).isEmpty ? [] : cells(line)
                if followsTable, case .table(let rows) = blocks.last {
                    // The line below the header only says that it is one.
                    if !cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "-: ".contains($0) } }) {
                        blocks[blocks.count - 1] = .table(rows + [Array((cells + Array(repeating: "", count: rows[0].count)).prefix(rows[0].count))])
                    }
                } else if !cells.isEmpty { blocks.append(.table([cells])) }
            } else if line.hasPrefix("#") {
                flush(); blocks.append(.heading(line.trimmingCharacters(in: CharacterSet(charactersIn: "# ")), line.prefix { $0 == "#" }.count))
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                flush(); blocks.append(.bullet("•", String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)))
            } else if let match = line.firstMatch(of: /^(\d{1,3})[.)]\s+(.+)$/) {
                flush(); blocks.append(.bullet("\(match.1).", String(match.2)))
            } else if line.hasPrefix(">") {
                flush()
                wasQuote = true
                let content = line.trimmingCharacters(in: CharacterSet(charactersIn: "> "))
                if let match = content.wholeMatch(of: /\[!(.*?)\]\s*(.*)/) { blocks.append(.callout(String(match.1), String(match.2))) }
                else if followsQuote, case .quote(let before) = blocks.last { blocks[blocks.count - 1] = .quote(before + "\n" + content) }
                else if followsQuote, case .callout(let title, let before) = blocks.last { blocks[blocks.count - 1] = .callout(title, before.isEmpty ? content : before + "\n" + content) }
                else { blocks.append(.quote(content)) }
            } else {
                if paragraph.isEmpty { open = n }
                paragraph.append(line)
            }
        }
        if let code { close(code) }
        flush()
        let lines = text.components(separatedBy: "\n")
        return blocks.indices.map { n in
            var end = n + 1 < starts.count ? starts[n + 1] : lines.count
            while end > starts[n] + 1, lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty { end -= 1 }
            return (block: blocks[n], line: starts[n], end: end)
        }
    }

    private static func cells(_ line: String) -> [String] {
        var line = Substring(line)
        if line.hasPrefix("|") { line = line.dropFirst() }
        if line.hasSuffix("|") { line = line.dropLast() }
        return line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    static func width(_ c: Character) -> Double { c == "*" ? 0 : c.isASCII ? 0.52 : 1 }

    static func inline(_ text: String) -> AttributedString {
        if text.contains("^["), case let pieces = Marker.pieces(text), pieces.contains(where: { $0.comment != nil }) {
            return pieces.reduce(into: AttributedString()) { out, piece in
                var part = inline(piece.text)
                if let comment = piece.comment { part[Marker.Key.self] = comment }
                out += part
            }
        }
        func parse(_ text: String) -> AttributedString {
            (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
        }
        let whole = parse(text)
        // Markdown expects spaces around bold text that begins or ends with a bracket or quotation
        // mark, which Chinese does not have: 签了**《条约》**（…）.
        guard !text.contains("`"), String(whole.characters).contains("**") else { return whole }
        var out = AttributedString(), rest = text[...]
        while let match = rest.firstMatch(of: /\*\*([^\s*](?:[^*]*[^\s*])?)\*\*/) {
            var bold = parse(String(match.1))
            for run in bold.runs { bold[run.range].inlinePresentationIntent = (run.inlinePresentationIntent ?? []).union(.stronglyEmphasized) }
            out += parse(String(rest[..<match.range.lowerBound])) + bold
            rest = rest[match.range.upperBound...]
        }
        return out + parse(String(rest))
    }

    /// To be read, with what the user marked and wrote about it.
    static func shown(_ text: String) -> AttributedString {
        var out = inline(text)
        guard text.contains("^[") else { return out }
        for (comment, range) in out.runs[Marker.Key.self].reversed() {
            guard let comment else { continue }
            out[range].backgroundColor = Theme.marker
            if !comment.isEmpty {
                var note = AttributedString("〔\(comment)〕")
                note.foregroundColor = Theme.muted
                out.insert(note, at: range.upperBound)
            }
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: size * 0.55) {
            ForEach(Array(NoteRow.rows(text) { _ in false }.enumerated()), id: \.offset) { _, row in NoteRowView(row: row, style: .screen(size)) }
        }
        .font(.system(size: size))
        .foregroundStyle(Theme.ink)
        .tint(Theme.signal)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Wraps its children onto as many rows as needed.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, point) in zip(subviews, arrange(bounds.width, subviews).points) {
            view.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }

    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> (points: [CGPoint], size: CGSize) {
        var points: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += row + spacing; row = 0 }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            row = max(row, size.height)
            widest = max(widest, x - spacing)
        }
        return (points, CGSize(width: widest, height: y + row))
    }
}
