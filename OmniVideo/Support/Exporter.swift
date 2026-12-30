import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum ExportOutput: String, CaseIterable, Identifiable {
    case notesPDF, notesWord, notesMarkdown, notesJSON, subtitles, text
    var id: String { rawValue }
    var title: String {
        switch self {
        case .notesPDF: L("笔记 PDF")
        case .notesWord: L("笔记 Word")
        case .notesMarkdown: L("笔记 Markdown（带图片）")
        case .notesJSON: L("笔记 JSON")
        case .subtitles: L("字幕 SRT + VTT")
        case .text: L("字幕纯文本")
        }
    }
    var needsNotes: Bool { [.notesPDF, .notesWord, .notesMarkdown, .notesJSON].contains(self) }

    func fileNames(_ base: String) -> [String] {
        switch self {
        case .notesPDF: ["\(base).pdf"]
        case .notesWord: ["\(base).docx"]
        case .notesMarkdown: ["\(base).md"]
        case .notesJSON: ["\(base).json"]
        case .subtitles: ["\(base).srt", "\(base).vtt"]
        case .text: ["\(base).txt"]
        }
    }
}

@MainActor
enum Exporter {
    static func safeName(_ title: String) -> String {
        let cleaned = title.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return cleaned.isEmpty ? "video" : String(cleaned.prefix(120))
    }

    /// A base name none of whose files exist yet, so nothing is ever overwritten.
    static func freeBase(_ title: String, _ outputs: Set<ExportOutput>, in directory: URL) -> String {
        let name = safeName(title)
        for n in 1... {
            let base = n == 1 ? name : "\(name) \(n)"
            let files = outputs.flatMap { $0.fileNames(base) } + (outputs.contains(.notesMarkdown) ? ["\(base) images"] : [])
            if !files.contains(where: { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }) { return base }
        }
        return name
    }

    static func export(_ item: MediaItem, _ outputs: Set<ExportOutput>, speakers: Bool, content: Subtitles.Content = .original, from library: Library, to directory: URL) throws -> [URL] {
        let base = freeBase(item.title, outputs, in: directory)
        let note = try library.db.note(item.id), lines = try library.db.lines(item.id)
        let frames = Dictionary(uniqueKeysWithValues: try library.db.frames(item.id).map { ($0.id, $0) })
        var written: [URL] = []
        func write(_ data: Data, _ name: String) throws {
            let url = directory.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            written.append(url)
        }
        for output in ExportOutput.allCases where outputs.contains(output) {
            if output.needsNotes ? note == nil : lines.isEmpty { continue }
            switch output {
            case .notesMarkdown:
                let folder = "\(base) images"
                let used = note!.sections.flatMap(\.frameIDs).compactMap { frames[$0] }
                if !used.isEmpty {
                    let target = directory.appendingPathComponent(folder)
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                    let marks = note!.sections.reduce(into: [String: [StillMark]]()) { $0.merge($1.marks ?? [:]) { a, _ in a } }
                    for frame in used where !FileManager.default.fileExists(atPath: target.appendingPathComponent(frame.file).path) {
                        let source = library.frameURL(frame, of: item.id), copy = target.appendingPathComponent(frame.file)
                        if let list = marks[Placed.ref(frame.id)], let image = MediaTools.thumbnail(source, maxPixels: 4000), let data = MediaTools.jpeg(MarkedStill.draw(list, on: image), quality: 0.9) { try data.write(to: copy) }
                        else { try FileManager.default.copyItem(at: source, to: copy) }
                    }
                }
                try write(Data(markdown(item, note!, frames, folder: folder).utf8), "\(base).md")
            case .notesJSON: try write(json(item, note!, frames), "\(base).json")
            case .notesPDF: try write(pdf(item, note!, frames, library), "\(base).pdf")
            case .notesWord: try write(word(item, note!, frames, library), "\(base).docx")
            case .subtitles:
                try write(Data(Subtitles.export(lines, as: .srt, speakers: speakers, content: content).utf8), "\(base).srt")
                try write(Data(Subtitles.export(lines, as: .vtt, speakers: speakers, content: content).utf8), "\(base).vtt")
            case .text: try write(Data(lines.map(content.text).joined(separator: "\n").utf8), "\(base).txt")
            }
        }
        return written
    }

    static func markdown(_ item: MediaItem, _ note: Note, _ frames: [String: Frame], folder: String) -> String {
        let path = folder.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? folder
        var footnotes: [String] = []
        func common(_ text: String) -> String { Marker.common(text, footnotes: &footnotes) }
        var out = "# \(item.title)\n\n\(common(note.overview))\n"
        if !note.highlights.isEmpty {
            out += "\n## \(item.kind == .conversation ? L("结论") : L("要点"))\n\n"
            out += note.highlights.map { "- \(common($0.text))" + ($0.time.map { " (\(Timecode.string($0)))" } ?? "") }.joined(separator: "\n") + "\n"
        }
        if !note.actions.isEmpty {
            out += "\n## \(L("待办"))\n\n"
            out += note.actions.map { "- [\($0.done ? "x" : " ")] \($0.text)" + ($0.owner.isEmpty ? "" : " — \($0.owner)") }.joined(separator: "\n") + "\n"
        }
        for diagram in note.diagrams ?? [] { out += "\n\(diagram.markdown)\n" }
        for (n, section) in note.sections.enumerated() {
            out += "\n## \(item.kind == .tutorial ? "\(n + 1). " : "")\(section.title)\n\n`\(Timecode.string(section.start))`\n"
            let left = section.unplaced
            func picture(_ frame: Frame, _ caption: String = "") -> String {
                "![\(caption.isEmpty ? Timecode.string(frame.time) : caption)](\(path)/\(frame.file))" + (caption.isEmpty ? "" : "\n*\(caption.replacingOccurrences(of: " | ", with: ": "))*")
                    + (section.marks?[Placed.ref(frame.id)] ?? []).enumerated().filter { !$1.text.isEmpty }.map { "  \n\($0 + 1). \($1.text)" }.joined()
            }
            func code(_ snippet: Snippet) -> String {
                snippet.kind == .formula ? "$$\(snippet.detail.isEmpty ? snippet.text : snippet.detail)$$" : "```\(snippet.detail)\n\(snippet.text)\n```"
            }
            let stills = left.frameIDs.compactMap { frames[$0] }.map { "\n\(picture($0))\n" }.joined()
            if !section.isLaidOut { out += stills }
            if !section.body.isEmpty {
                let ids = Dictionary(section.frameIDs.map { (Placed.ref($0), $0) }) { a, _ in a }
                out += "\n" + section.body.components(separatedBy: "\n").compactMap { line -> String? in
                    guard let placed = Placed(line) else {
                        // Headings go below that of the section, and the lines of an exchange stay lines.
                        let line = common(line)
                        if line.hasPrefix("## ") { return "#" + line }
                        let text = line.replacing(/^\s*>\s*\[!(.*?)\]\s*/) { "> **\($0.1)**  \n> " }
                        return line.hasPrefix(">") ? text + "  " : text
                    }
                    if let diagram = section.diagrams?.first(where: { $0.ref == placed.ref }) { return "\n\(diagram.markdown)\n" }
                    if let snippet = section.snippets.first(where: { $0.ref == placed.ref }) { return "\n\(code(snippet))\n" }
                    return ids[placed.ref].flatMap { frames[$0] }.map { "\n\(picture($0, placed.caption))\n" }
                }.joined(separator: "\n").replacing(/\n{3,}/, with: "\n\n") + "\n"
            }
            if section.isLaidOut { out += stills }
            for snippet in left.snippets { out += "\n\(code(snippet))\n" }
            for diagram in left.diagrams { out += "\n\(diagram.markdown)\n" }
        }
        if !footnotes.isEmpty { out += "\n" + footnotes.enumerated().map { "[^\($0 + 1)]: \($1.replacingOccurrences(of: "\n", with: " "))\n" }.joined() }
        return out
    }

    private static func json(_ item: MediaItem, _ note: Note, _ frames: [String: Frame]) throws -> Data {
        func diagrams(_ list: [Diagram]?) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(list ?? [])) }
        let object: [String: Any] = [
            "title": item.title, "duration": item.duration, "kind": item.kind.rawValue, "tags": item.tags, "overview": note.overview,
            "highlights": note.highlights.map { ["text": $0.text, "time": $0.time ?? NSNull()] as [String: Any] },
            "actions": note.actions.map { ["text": $0.text, "owner": $0.owner, "done": $0.done] as [String: Any] },
            "diagrams": try diagrams(note.diagrams),
            "sections": try note.sections.map { section in
                ["start": section.start, "title": section.title, "body": section.body,
                 "marks": (section.marks ?? [:]).mapValues { $0.map { ["kind": $0.kind.rawValue, "x": $0.x, "y": $0.y, "w": $0.w, "h": $0.h, "text": $0.text] as [String: Any] } },
                 "stills": section.frameIDs.compactMap { frames[$0]?.time },
                 "pictures": section.frameIDs.compactMap { id in frames[id].map { ["ref": Placed.ref(id), "time": $0.time] as [String: Any] } },
                 "snippets": section.snippets.map { ["kind": $0.kind.rawValue, "detail": $0.detail, "text": $0.text] },
                 "diagrams": try diagrams(section.diagrams)] as [String: Any]
            },
        ]
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    // MARK: Word

    static func word(_ item: MediaItem, _ note: Note, _ frames: [String: Frame], _ library: Library) -> Data {
        var file = WordFile(title: item.title)
        func grey(_ text: String) -> String { WordFile.plain(text, color: "56626A", size: 9.5) }
        func heading(_ text: String, _ level: Int, time: Double? = nil) -> String {
            WordFile.paragraph(WordFile.plain(text) + (time.map { grey("   " + Timecode.string($0)) } ?? ""), style: "Heading\(level)")
        }
        func table(_ rows: [[String]]) -> String {
            let count = rows.map(\.count).max() ?? 0
            let shares = (0..<count).map { n in min(max(rows.compactMap { n < $0.count ? $0[n].reduce(0) { $0 + MarkdownText.width($1) } : nil }.max() ?? 0, 5), 24) + 1 }
            let cells = rows.enumerated().map { n, row in (row + Array(repeating: "", count: count - row.count)).map { WordFile.paragraph(file.rich($0, bold: n == 0), more: "<w:spacing w:after=\"0\"/>") } }
            return WordFile.table(cells, shares: shares, hasLines: true)
        }
        func diagram(_ diagram: Diagram) -> String {
            let title = WordFile.paragraph(WordFile.plain(diagram.title.isEmpty ? diagram.kind.title : diagram.title, bold: true), keepsWithNext: true)
            // What is a table stays one that can be worked on.
            if diagram.kind == .comparison { return title + table([diagram.columns] + diagram.rows) }
            var plain = diagram
            plain.title = ""
            guard let image = DiagramDrawing.picture(plain), let bitmap = image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)), let data = bitmap.representation(using: .png, properties: [:]) else { return "" }
            return title + file.picture(data, type: "png", size: image.size, height: 600, name: diagram.title)
        }
        func still(_ frame: Frame, _ caption: Placed, _ marks: [StillMark], width: CGFloat) -> String {
            guard let image = MediaTools.thumbnail(library.frameURL(frame, of: item.id), maxPixels: 1600), let data = MediaTools.jpeg(MarkedStill.draw(marks, on: image), quality: 0.85) else { return "" }
            let (title, text) = caption.parts
            var lines = title.isEmpty ? "" : WordFile.plain(title, bold: true, color: "101619")
            if !text.isEmpty { lines += (lines.isEmpty ? "" : "<w:r><w:br/></w:r>") + WordFile.plain(text) }
            for (n, mark) in marks.enumerated() where !mark.text.isEmpty { lines += (lines.isEmpty ? "" : "<w:r><w:br/></w:r>") + WordFile.plain("\(n + 1)  ", bold: true, color: "101619") + WordFile.plain(mark.text) }
            return file.picture(data, type: "jpeg", size: CGSize(width: image.width, height: image.height), width: min(width, 400), height: 260, name: title.isEmpty ? Timecode.string(frame.time) : title, keepsWithNext: !lines.isEmpty)
                + (lines.isEmpty ? "" : WordFile.paragraph(lines, style: "Caption"))
        }
        func blocks(_ list: [MarkdownText.Block], in section: NoteSection?, placed: ([Placed], CGFloat) -> String = { _, _ in "" }) -> String {
            var wasNumber: Int?
            return list.map { block -> String in
                defer { if case .bullet(let mark, _) = block, let n = Int(mark.dropLast()) { wasNumber = n } else { wasNumber = nil } }
                switch block {
                case .paragraph(let s): return WordFile.paragraph(file.rich(s))
                case .heading(let s, let level): return WordFile.paragraph(file.rich(s), style: level <= 2 ? "Heading2" : "Heading3")
                case .bullet(let mark, let s):
                    let number = Int(mark.dropLast())
                    return file.item(file.rich(s), number.map { n in .number(n, restarts: wasNumber.map { $0 >= n } ?? true) } ?? .bullet)
                case .quote(let s): return WordFile.paragraph(file.rich(s), style: "Quote")
                case .callout(let title, let s):
                    return (title.isEmpty ? "" : WordFile.paragraph(WordFile.plain(title, bold: true, color: "56626A", size: 9.5), style: "Box", keepsWithNext: !s.isEmpty, more: s.isEmpty ? "" : "<w:spacing w:after=\"0\"/>"))
                        + (s.isEmpty ? "" : WordFile.paragraph(file.rich(s), style: "Box"))
                case .code(let s): return WordFile.paragraph(WordFile.plain(s), style: "Code")
                case .table(let rows): return table(rows)
                case .placed(let list): return placed(list, WordFile.width)
                }
            }.joined()
        }

        file.add(WordFile.paragraph(WordFile.plain(item.title), style: "Title"))
        file.add(WordFile.paragraph(grey("\(item.kind.title)  ·  \(Timecode.spoken(item.duration))")))
        file.add(blocks(MarkdownText.blocks(note.overview), in: nil))
        if !note.highlights.isEmpty {
            file.add(heading(item.kind == .conversation ? L("结论") : L("要点"), 1))
            for h in note.highlights { file.add(file.item(file.rich(h.text) + (h.time.map { grey("   " + Timecode.string($0)) } ?? ""), .bullet)) }
        }
        if !note.actions.isEmpty {
            file.add(heading(L("待办"), 1))
            for a in note.actions { file.add(WordFile.paragraph(WordFile.plain((a.done ? "☑  " : "☐  ") + a.text + (a.owner.isEmpty ? "" : "（\(a.owner)）")), style: "ListParagraph")) }
        }
        for d in note.diagrams ?? [] { file.add(diagram(d)) }
        for (n, section) in note.sections.enumerated() {
            file.add(heading((item.kind == .tutorial ? "\(n + 1). " : "") + section.title, 1, time: section.start))
            func code(_ snippet: Snippet) -> String { WordFile.paragraph(WordFile.plain(snippet.text), style: snippet.kind == .formula ? "Quote" : "Code") }
            func one(_ placed: Placed, _ width: CGFloat) -> String {
                if let d = section.diagrams?.first(where: { $0.ref == placed.ref }) { return diagram(d) }
                if let snippet = section.snippets.first(where: { $0.ref == placed.ref }) { return code(snippet) }
                guard placed.isStill, let frame = frames["\(item.id)/\(placed.ref)"] else { return "" }
                return still(frame, placed, section.marks?[placed.ref] ?? [], width: width)
            }
            /// Several stills stand beside each other, everything else one below the other.
            func placed(_ list: [Placed], _ width: CGFloat) -> String {
                guard list.count > 1, list.allSatisfy(\.isStill) else { return list.map { one($0, width) }.joined() }
                let columns = list.count == 2 || list.count == 4 ? 2 : 3
                let rows = stride(from: 0, to: list.count, by: columns).map { first in
                    (first..<first + columns).map { $0 < list.count ? one(list[$0], width / CGFloat(columns) - 10) : "" }
                }
                return WordFile.table(rows, shares: Array(repeating: 1, count: columns), hasLines: false)
            }
            let left = section.unplaced, stills = left.frameIDs.map { Placed(ref: Placed.ref($0)) }
            if !section.isLaidOut { file.add(stills.map { one($0, WordFile.width) }.joined()) }
            let rows = NoteRow.rows(section.body) { placed in
                section.diagrams?.contains { $0.ref == placed.ref } == true || section.snippets.contains { $0.ref == placed.ref } || frames["\(item.id)/\(placed.ref)"] != nil
            }
            // Lists go on from one block to the next, so blocks that follow each other are written together.
            var open: [MarkdownText.Block] = []
            func close() { file.add(blocks(open, in: section, placed: placed)); open = [] }
            for row in rows {
                switch row {
                case .block(let block): open.append(block)
                case .side(let picture, let beside):
                    close()
                    if picture.isStill { file.add(WordFile.table([[blocks(beside, in: section), one(picture, WordFile.width * 0.43)]], shares: [54, 46], hasLines: false)) }
                    else { file.add(one(picture, WordFile.width) + blocks(beside, in: section)) }
                }
            }
            close()
            if section.isLaidOut { file.add(stills.map { one($0, WordFile.width) }.joined()) }
            for snippet in left.snippets { file.add(code(snippet)) }
            for d in left.diagrams { file.add(diagram(d)) }
        }
        return file.data()
    }

    // MARK: PDF

    /// Lays the notes out on A4 pages. Text stays selectable.
    static func pdf(_ item: MediaItem, _ note: Note, _ frames: [String: Frame], _ library: Library) throws -> Data {
        let page = CGSize(width: 595, height: 842), margin: CGFloat = 54
        let width = page.width - margin * 2
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: page)
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &box, [kCGPDFContextTitle: item.title, kCGPDFContextCreator: "Reelread"] as CFDictionary) else { throw MediaError.unreadable }

        // `keepWithNext` stops a heading from being stranded at the bottom of a page. `before` is
        // room above, which the top of a page does not need. `chapter` is listed in the sidebar.
        var blocks: [(view: AnyView, before: CGFloat, gap: CGFloat, keepWithNext: Bool, isDrawing: Bool, chapter: String?)] = []
        func add(_ view: some View, before: CGFloat = 0, gap: CGFloat = 8, keepWithNext: Bool = false, isDrawing: Bool = false, chapter: String? = nil) {
            blocks.append((AnyView(view), before, gap, keepWithNext, isDrawing, chapter))
        }
        func addHeading(_ text: String) { add(Text(text).font(.system(size: 14, weight: .semibold)), before: 14, gap: 6, keepWithNext: true, chapter: text) }
        func add(_ diagrams: [Diagram]?) {
            for diagram in diagrams ?? [] {
                if !diagram.title.isEmpty { add(Text(diagram.title).font(.system(size: 11, weight: .semibold)), before: 6, gap: 7, keepWithNext: true) }
                add(DiagramDrawing(diagram: diagram, style: .print), gap: 14, isDrawing: DiagramDrawing.isTree(diagram.kind))
            }
        }
        func body(_ text: String) {
            for block in MarkdownText.blocks(text) { add(PrintBlock(block: block), gap: 6) }
        }

        add(Text(item.title).font(.system(size: 22, weight: .semibold)), gap: 6)
        add(Text("\(item.kind.title)  ·  \(Timecode.spoken(item.duration))").font(.system(size: 10)).foregroundStyle(Color(white: 0.4)), gap: 12)
        body(note.overview)
        if !note.highlights.isEmpty {
            addHeading(item.kind == .conversation ? L("结论") : L("要点"))
            for h in note.highlights { add(PrintBlock(block: .bullet("•", h.text)), gap: 5) }
        }
        if !note.actions.isEmpty {
            addHeading(L("待办"))
            for a in note.actions { add(PrintBlock(block: .bullet(a.done ? "☑" : "☐", a.text + (a.owner.isEmpty ? "" : "（\(a.owner)）"))), gap: 5) }
        }
        add(note.diagrams)
        for (n, section) in note.sections.enumerated() {
            add(HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text((item.kind == .tutorial ? "\(n + 1). " : "") + section.title).font(.system(size: 14, weight: .semibold))
                Text(Timecode.string(section.start)).font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Color(white: 0.4))
            }, before: 14, gap: 8, keepWithNext: true, chapter: section.title)
            let left = section.unplaced
            var style = NoteStyle.print
            style.marks = section.marks ?? [:]
            func stills() {
                for frame in left.frameIDs.compactMap({ frames[$0] }) {
                    let marks = style.marks[Placed.ref(frame.id)] ?? []
                    guard let image = picture(library.frameURL(frame, of: item.id), marks) else { continue }
                    // Small enough for two or three to share a page, still sharp when zoomed in.
                    let scale = min(370 / CGFloat(image.width), 230 / CGFloat(image.height))
                    add(printed(image).frame(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale), gap: 8)
                    if !marks.isEmpty { add(MarkLegend(marks: marks, size: 9.5, ink: .black), gap: 8) }
                }
            }
            func code(_ snippet: Snippet) -> BlockView { BlockView(block: snippet.kind == .formula ? .paragraph(snippet.text) : .code(snippet.text), style: .print, draw: nil) }
            func draw(_ placed: Placed) -> AnyView? {
                if let snippet = section.snippets.first(where: { $0.ref == placed.ref }) { return AnyView(code(snippet)) }
                guard placed.isStill, let frame = frames["\(item.id)/\(placed.ref)"], let image = picture(library.frameURL(frame, of: item.id), style.marks[placed.ref] ?? []) else { return nil }
                return AnyView(printed(image).aspectRatio(CGFloat(image.width) / CGFloat(image.height), contentMode: .fit).frame(maxHeight: 250, alignment: .leading))
            }
            if !section.isLaidOut { stills() }
            let rows = NoteRow.rows(section.body, exists: { placed in
                section.diagrams?.contains { $0.ref == placed.ref } == true || section.snippets.contains { $0.ref == placed.ref } || frames["\(item.id)/\(placed.ref)"] != nil
            })
            for (i, row) in rows.enumerated() {
                // Diagrams have their own way of fitting on a page.
                if case .block(.placed(let list)) = row, let diagrams = section.diagrams?.filter({ d in list.contains { $0.ref == d.ref } }), !diagrams.isEmpty {
                    add(diagrams)
                    let rest = list.filter { p in !diagrams.contains { $0.ref == p.ref } }
                    if !rest.isEmpty { add(NoteRowView(row: .block(.placed(rest)), style: style, draw: draw).font(.system(size: 11)), gap: 10) }
                    continue
                }
                if case .side(let placed, let blocks) = row, let diagram = section.diagrams?.first(where: { $0.ref == placed.ref }) {
                    add([diagram])
                    for block in blocks { add(BlockView(block: block, style: .print, draw: nil).font(.system(size: 11)), gap: 6) }
                    continue
                }
                var isPicture = false, isHeading = false
                switch row {
                case .side, .block(.placed), .block(.table), .block(.callout): isPicture = true
                case .block(.heading): isHeading = true
                // The words that lead up to a picture or table stay on the same page.
                case .block(.paragraph) where i == 0 && rows.count > 1:
                    switch rows[1] {
                    case .side, .block(.placed), .block(.table): isHeading = true
                    default: break
                    }
                default: break
                }
                add(NoteRowView(row: row, style: style, draw: draw).font(.system(size: 11)), gap: isPicture ? 10 : 6, keepWithNext: isHeading)
            }
            if section.isLaidOut { stills() }
            for snippet in left.snippets { add(code(snippet).font(.system(size: 11)), gap: 8) }
            add(left.diagrams)
        }

        let room = page.height - margin * 2
        let renderers = blocks.map { block in
            // Mind maps and flows take the width they need, and are then scaled down to the page.
            let view = block.isDrawing ? AnyView(block.view.fixedSize())
                : AnyView(block.view.frame(width: width, alignment: .leading).fixedSize(horizontal: false, vertical: true))
            let renderer = ImageRenderer(content: view.foregroundStyle(.black).environment(\.colorScheme, .light))
            renderer.proposedSize = ProposedViewSize(width: block.isDrawing ? nil : width, height: nil)
            return renderer
        }
        func fit(_ size: CGSize) -> CGFloat { min(1, room / max(size.height, 1), width / max(size.width, 1)) }
        var heights: [CGFloat] = []
        for renderer in renderers { renderer.render { size, _ in heights.append(size.height * fit(size)) } }

        var y = margin, number = 1
        var chapters: [[CFString: Any]] = []
        func endPage() {
            let footer = ImageRenderer(content: Text("\(number)").font(.system(size: 9)).foregroundStyle(Color(white: 0.4)))
            footer.render { size, draw in
                context.saveGState()
                context.translateBy(x: (page.width - size.width) / 2, y: margin / 2 - size.height / 2)
                draw(context)
                context.restoreGState()
            }
            context.endPDFPage()
        }
        context.beginPDFPage(nil)
        for (n, block) in blocks.enumerated() {
            if y > margin { y += block.before }
            var needed = heights[n], last = n
            while blocks[last].keepWithNext, last + 1 < blocks.count {
                needed += blocks[last].gap + heights[last + 1]
                last += 1
            }
            renderers[n].render { size, draw in
                if y + needed > page.height - margin, y > margin {
                    endPage()
                    context.beginPDFPage(nil)
                    y = margin
                    number += 1
                }
                if let chapter = block.chapter {
                    chapters.append([kCGPDFOutlineTitle: chapter, kCGPDFOutlineDestination: number])
                }
                // Something taller than a page is shrunk to fit rather than cut off.
                let scale = fit(size)
                context.saveGState()
                context.translateBy(x: margin, y: page.height - y - size.height * scale)
                context.scaleBy(x: scale, y: scale)
                draw(context)
                context.restoreGState()
                y += size.height * scale + block.gap
            }
        }
        endPage()
        if !chapters.isEmpty { CGPDFContextSetOutline(context, [kCGPDFOutlineChildren: chapters] as CFDictionary) }
        context.closePDF()
        return PDFText.corrected(data as Data)
    }

    /// As a JPEG, which a PDF keeps as it is. Other pictures are stored pixel by pixel.
    private static func picture(_ url: URL, _ marks: [StillMark]) -> CGImage? {
        guard let image = MediaTools.thumbnail(url, maxPixels: 1200).map({ MarkedStill.draw(marks, on: $0) }) else { return nil }
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return image }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(target), let provider = CGDataProvider(data: data) else { return image }
        return CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) ?? image
    }

    private static func printed(_ image: CGImage) -> some View {
        Image(decorative: image, scale: 1).resizable().border(Color(white: 0.85), width: 0.5)
    }

    private struct PrintBlock: View {
        let block: MarkdownText.Block
        var body: some View { BlockView(block: block, style: .print, draw: nil).font(.system(size: 11)) }
    }
}
