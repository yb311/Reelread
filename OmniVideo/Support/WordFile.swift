import CoreGraphics
import Foundation

/// Writes a Word document: real headings, lists, tables, comments and pictures, so that it can be
/// worked on further. Sizes are in points.
struct WordFile {
    /// How text looks, and what was added to it.
    typealias Run = (text: String, style: RichText.Style)

    enum List: Equatable { case bullet, number(Int, restarts: Bool) }

    static let width: CGFloat = 451 // A4 with margins of 72 points.

    var title: String
    private var body = ""
    private var links: [String] = []
    private var media: [(data: Data, type: String)] = []
    private var comments: [String] = []
    /// Where each numbered list begins.
    private var lists: [Int] = []
    private var drawings = 0

    init(title: String) { self.title = title }

    // MARK: Content

    static func escaped(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.value >= 32 || $0 == "\n" || $0 == "\t" }))
            .replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func text(_ text: String) -> String {
        text.components(separatedBy: "\n").map { "<w:t xml:space=\"preserve\">\(escaped($0))</w:t>" }.joined(separator: "<w:br/>")
    }

    static func plain(_ text: String, bold: Bool = false, color: String? = nil, size: CGFloat? = nil) -> String {
        let look = (bold ? "<w:b/>" : "") + (color.map { "<w:color w:val=\"\($0)\"/>" } ?? "") + (size.map { "<w:sz w:val=\"\(Int($0 * 2))\"/><w:szCs w:val=\"\(Int($0 * 2))\"/>" } ?? "")
        return "<w:r>\(look.isEmpty ? "" : "<w:rPr>\(look)</w:rPr>")\(Self.text(text))</w:r>"
    }

    /// Words with their marks. What the user wrote about a passage becomes a comment beside it.
    mutating func rich(_ markdown: String, bold: Bool = false) -> String {
        let runs = RichText.runs(markdown)
        var out = "", open: Int?
        for (n, run) in runs.enumerated() {
            let style = run.style, before = n > 0 ? runs[n - 1].style.marker : nil, next = n + 1 < runs.count ? runs[n + 1].style.marker : nil
            if let note = style.marker, !note.isEmpty, before != note {
                comments.append(note)
                open = comments.count - 1
                out += "<w:commentRangeStart w:id=\"\(open!)\"/>"
            }
            var look = ""
            if style.link != nil { look += "<w:rStyle w:val=\"Hyperlink\"/>" }
            if style.code { look += "<w:rFonts w:ascii=\"Menlo\" w:hAnsi=\"Menlo\" w:cs=\"Menlo\"/>" }
            if style.bold || bold { look += "<w:b/>" }
            if style.italic { look += "<w:i/>" }
            if style.marker != nil { look += "<w:highlight w:val=\"yellow\"/>" }
            let piece = "<w:r>\(look.isEmpty ? "" : "<w:rPr>\(look)</w:rPr>")\(Self.text(run.text))</w:r>"
            if let link = style.link {
                links.append(link)
                out += "<w:hyperlink r:id=\"link\(links.count)\">\(piece)</w:hyperlink>"
            } else { out += piece }
            if let id = open, next != style.marker {
                out += "<w:commentRangeEnd w:id=\"\(id)\"/><w:r><w:commentReference w:id=\"\(id)\"/></w:r>"
                open = nil
            }
        }
        return out
    }

    static func paragraph(_ content: String, style: String? = nil, keepsWithNext: Bool = false, more: String = "") -> String {
        let look = (style.map { "<w:pStyle w:val=\"\($0)\"/>" } ?? "") + (keepsWithNext ? "<w:keepNext/>" : "") + more
        return "<w:p>\(look.isEmpty ? "" : "<w:pPr>\(look)</w:pPr>")\(content)</w:p>"
    }

    mutating func item(_ content: String, _ list: List) -> String {
        var id = 1
        if case .number(let n, let restarts) = list {
            if restarts || lists.isEmpty { lists.append(n) }
            id = lists.count + 1
        }
        return Self.paragraph(content, style: "ListParagraph", more: "<w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"\(id)\"/></w:numPr>")
    }

    /// A picture in a paragraph of its own, at most `width` wide and `height` high.
    mutating func picture(_ data: Data, type: String, size: CGSize, width: CGFloat = Self.width, height: CGFloat = 300, name: String, keepsWithNext: Bool = false) -> String {
        guard size.width > 0, size.height > 0 else { return "" }
        media.append((data, type))
        drawings += 1
        let scale = min(width / size.width, height / size.height), w = Int(size.width * scale * 12700), h = Int(size.height * scale * 12700)
        let drawing = """
        <w:r><w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0"><wp:extent cx="\(w)" cy="\(h)"/><wp:docPr id="\(drawings)" name="Picture \(drawings)" descr="\(Self.escaped(name))"/>\
        <a:graphic xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture">\
        <pic:pic xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:nvPicPr><pic:cNvPr id="\(drawings)" name="Picture \(drawings)"/><pic:cNvPicPr/></pic:nvPicPr>\
        <pic:blipFill><a:blip r:embed="media\(media.count)"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>\
        <pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="\(w)" cy="\(h)"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r>
        """
        return Self.paragraph(drawing, style: "Picture", keepsWithNext: keepsWithNext)
    }

    /// `cells` hold paragraphs. Without lines it only sets things beside each other.
    static func table(_ rows: [[String]], shares: [Double], hasLines: Bool) -> String {
        let all = max(shares.reduce(0, +), 1), widths = shares.map { Int($0 / all * Double(width) * 20) }
        let line = { (name: String) in "<w:\(name) w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"D0D5D8\"/>" }
        let borders = hasLines ? "<w:tblBorders>\(["top", "left", "bottom", "right", "insideH", "insideV"].map(line).joined())</w:tblBorders>" : ""
        let margins = hasLines ? "<w:tblCellMar><w:top w:w=\"60\" w:type=\"dxa\"/><w:left w:w=\"110\" w:type=\"dxa\"/><w:bottom w:w=\"60\" w:type=\"dxa\"/><w:right w:w=\"110\" w:type=\"dxa\"/></w:tblCellMar>"
            : "<w:tblCellMar><w:left w:w=\"0\" w:type=\"dxa\"/><w:right w:w=\"200\" w:type=\"dxa\"/></w:tblCellMar>"
        let body = rows.enumerated().map { n, row in
            "<w:tr><w:trPr><w:cantSplit/>\(hasLines && n == 0 ? "<w:tblHeader/>" : "")</w:trPr>" + zip(row, widths).map { cell, width in
                "<w:tc><w:tcPr><w:tcW w:w=\"\(width)\" w:type=\"dxa\"/>\(hasLines && n == 0 ? "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"F0F1F2\"/>" : "")</w:tcPr>\(cell.isEmpty ? "<w:p/>" : cell)</w:tc>"
            }.joined() + "</w:tr>"
        }.joined()
        // A paragraph has to follow, or two tables would become one.
        return "<w:tbl><w:tblPr><w:tblW w:w=\"\(widths.reduce(0, +))\" w:type=\"dxa\"/>\(borders)<w:tblLayout w:type=\"fixed\"/>\(margins)</w:tblPr><w:tblGrid>\(widths.map { "<w:gridCol w:w=\"\($0)\"/>" }.joined())</w:tblGrid>\(body)</w:tbl><w:p><w:pPr><w:spacing w:after=\"60\" w:line=\"120\" w:lineRule=\"exact\"/></w:pPr></w:p>"
    }

    mutating func add(_ xml: String) { body += xml }

    // MARK: The file

    private static let head = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
    private static let names = "xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" xmlns:wp=\"http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing\""

    func data() -> Data {
        let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships", date = Date().formatted(.iso8601)
        func rels(_ list: [(id: String, type: String, target: String, isOutside: Bool)]) -> String {
            Self.head + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">" + list.map {
                "<Relationship Id=\"\($0.id)\" Type=\"\($0.type)\" Target=\"\(Self.escaped($0.target))\"\($0.isOutside ? " TargetMode=\"External\"" : "")/>"
            }.joined() + "</Relationships>"
        }
        var zip = Zip()
        func add(_ name: String, _ text: String) { zip.add(name, Data(text.utf8)) }
        let main = "application/vnd.openxmlformats-officedocument.wordprocessingml"
        add("[Content_Types].xml", Self.head + """
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>\
        <Default Extension="jpeg" ContentType="image/jpeg"/><Default Extension="png" ContentType="image/png"/><Override PartName="/word/document.xml" ContentType="\(main).document.main+xml"/>\
        <Override PartName="/word/styles.xml" ContentType="\(main).styles+xml"/><Override PartName="/word/numbering.xml" ContentType="\(main).numbering+xml"/><Override PartName="/word/comments.xml" ContentType="\(main).comments+xml"/>\
        <Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/></Types>
        """)
        add("_rels/.rels", rels([("main", office + "/officeDocument", "word/document.xml", false),
                                 ("core", "http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties", "docProps/core.xml", false)]))
        add("docProps/core.xml", Self.head + """
        <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">\
        <dc:title>\(Self.escaped(title))</dc:title><dc:creator>Reelread</dc:creator><dcterms:created xsi:type="dcterms:W3CDTF">\(date)</dcterms:created></cp:coreProperties>
        """)
        add("word/document.xml", Self.head + "<w:document \(Self.names)><w:body>\(body)<w:sectPr><w:pgSz w:w=\"11906\" w:h=\"16838\"/><w:pgMar w:top=\"1440\" w:right=\"1440\" w:bottom=\"1440\" w:left=\"1440\" w:header=\"708\" w:footer=\"708\" w:gutter=\"0\"/></w:sectPr></w:body></w:document>")
        var targets = ["styles", "numbering", "comments"].map { (id: $0, type: office + "/" + $0, target: $0 + ".xml", isOutside: false) }
        for (n, link) in links.enumerated() { targets.append((id: "link\(n + 1)", type: office + "/hyperlink", target: link, isOutside: true)) }
        for (n, file) in media.enumerated() { targets.append((id: "media\(n + 1)", type: office + "/image", target: "media/image\(n + 1).\(file.type)", isOutside: false)) }
        add("word/_rels/document.xml.rels", rels(targets))
        add("word/styles.xml", Self.styles)
        add("word/numbering.xml", numbering)
        add("word/comments.xml", Self.head + "<w:comments \(Self.names)>" + comments.enumerated().map {
            "<w:comment w:id=\"\($0)\" w:author=\"\(Self.escaped(L("我")))\" w:date=\"\(date)\" w:initials=\"R\">\(Self.paragraph(Self.plain($1)))</w:comment>"
        }.joined() + "</w:comments>")
        for (n, file) in media.enumerated() { zip.add("word/media/image\(n + 1).\(file.type)", file.data) }
        return zip.finished()
    }

    private var numbering: String {
        func kind(_ id: Int, _ format: String, _ text: String) -> String {
            "<w:abstractNum w:abstractNumId=\"\(id)\"><w:multiLevelType w:val=\"singleLevel\"/><w:lvl w:ilvl=\"0\"><w:start w:val=\"1\"/><w:numFmt w:val=\"\(format)\"/><w:lvlText w:val=\"\(text)\"/><w:lvlJc w:val=\"left\"/><w:pPr><w:ind w:left=\"400\" w:hanging=\"320\"/></w:pPr></w:lvl></w:abstractNum>"
        }
        return Self.head + "<w:numbering \(Self.names)>" + kind(0, "bullet", "•") + kind(1, "decimal", "%1.") + "<w:num w:numId=\"1\"><w:abstractNumId w:val=\"0\"/></w:num>" + lists.enumerated().map {
            "<w:num w:numId=\"\($0 + 2)\"><w:abstractNumId w:val=\"1\"/><w:lvlOverride w:ilvl=\"0\"><w:startOverride w:val=\"\($1)\"/></w:lvlOverride></w:num>"
        }.joined() + "</w:numbering>"
    }

    private static var styles: String {
        func style(_ id: String, _ name: String, _ paragraph: String, _ run: String = "", basedOn: String? = "Normal", next: String? = nil) -> String {
            "<w:style w:type=\"paragraph\" \(id == "Normal" ? "w:default=\"1\" " : "")w:styleId=\"\(id)\"><w:name w:val=\"\(name)\"/>\(basedOn.map { "<w:basedOn w:val=\"\($0)\"/>" } ?? "")\(next.map { "<w:next w:val=\"\($0)\"/>" } ?? "")<w:qFormat/><w:pPr>\(paragraph)</w:pPr><w:rPr>\(run)</w:rPr></w:style>"
        }
        func size(_ points: Double) -> String { "<w:sz w:val=\"\(Int(points * 2))\"/><w:szCs w:val=\"\(Int(points * 2))\"/>" }
        func heading(_ level: Int, _ points: Double, before: Int) -> String {
            style("Heading\(level)", "heading \(level)", "<w:keepNext/><w:keepLines/><w:spacing w:before=\"\(before)\" w:after=\"100\" w:line=\"300\" w:lineRule=\"auto\"/><w:outlineLvl w:val=\"\(level - 1)\"/>", "<w:b/>" + size(points), next: "Normal")
        }
        return head + "<w:styles \(names)><w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii=\"Arial\" w:hAnsi=\"Arial\" w:cs=\"Arial\" w:eastAsia=\"Microsoft YaHei\"/><w:color w:val=\"101619\"/>\(size(11))</w:rPr></w:rPrDefault><w:pPrDefault/></w:docDefaults>"
            + style("Normal", "Normal", "<w:spacing w:after=\"120\" w:line=\"324\" w:lineRule=\"auto\"/>", basedOn: nil)
            + style("Title", "Title", "<w:spacing w:after=\"80\" w:line=\"288\" w:lineRule=\"auto\"/>", "<w:b/>" + size(22), next: "Normal")
            + heading(1, 16, before: 360) + heading(2, 13, before: 200) + heading(3, 11.5, before: 160)
            + style("ListParagraph", "List Paragraph", "<w:spacing w:after=\"60\"/>")
            + style("Quote", "Quote", "<w:pBdr><w:left w:val=\"single\" w:sz=\"12\" w:space=\"10\" w:color=\"D0D5D8\"/></w:pBdr><w:ind w:left=\"240\"/>")
            + style("Box", "Box", "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"F0F1F2\"/><w:ind w:left=\"140\" w:right=\"140\"/>")
            + style("Code", "Code", "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"F0F1F2\"/><w:spacing w:line=\"264\" w:lineRule=\"auto\"/><w:ind w:left=\"140\" w:right=\"140\"/>", "<w:rFonts w:ascii=\"Menlo\" w:hAnsi=\"Menlo\" w:cs=\"Menlo\"/>" + size(9.5))
            + style("Picture", "Picture", "<w:spacing w:before=\"80\" w:after=\"60\" w:line=\"240\" w:lineRule=\"auto\"/>")
            + style("Caption", "caption", "<w:spacing w:after=\"160\" w:line=\"288\" w:lineRule=\"auto\"/>", "<w:color w:val=\"56626A\"/>" + size(9.5))
            + "<w:style w:type=\"character\" w:styleId=\"Hyperlink\"><w:name w:val=\"Hyperlink\"/><w:rPr><w:color w:val=\"2F6FB0\"/><w:u w:val=\"single\"/></w:rPr></w:style></w:styles>"
    }
}

/// Puts files together without packing them any smaller: the pictures in them already are.
struct Zip {
    private var body = Data(), index = Data(), count: UInt16 = 0

    private static let table: [UInt32] = (0..<256).map { n in (0..<8).reduce(UInt32(n)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 } }
    static func checksum(_ data: Data) -> UInt32 { ~data.reduce(~UInt32(0)) { table[Int(($0 ^ UInt32($1)) & 0xFF)] ^ ($0 >> 8) } }

    mutating func add(_ name: String, _ data: Data) {
        let name = Data(name.utf8), size = UInt32(data.count), start = UInt32(body.count)
        var head = Data()
        // Version 2.0, names in UTF-8, stored as it is, 1 January 2026.
        head.put(UInt16(20)); head.put(UInt16(0x0800)); head.put(UInt16(0)); head.put(UInt16(0)); head.put(UInt16(0x5C21))
        head.put(Self.checksum(data)); head.put(size); head.put(size); head.put(UInt16(name.count)); head.put(UInt16(0))
        body.put(UInt32(0x0403_4B50)); body += head + name + data
        index.put(UInt32(0x0201_4B50)); index.put(UInt16(20)); index += head
        index.put(UInt16(0)); index.put(UInt16(0)); index.put(UInt16(0)); index.put(UInt32(0)); index.put(start); index += name
        count += 1
    }

    func finished() -> Data {
        var out = body + index
        out.put(UInt32(0x0605_4B50)); out.put(UInt16(0)); out.put(UInt16(0)); out.put(count); out.put(count)
        out.put(UInt32(index.count)); out.put(UInt32(body.count)); out.put(UInt16(0))
        return out
    }
}

private extension Data {
    mutating func put<T: FixedWidthInteger>(_ value: T) { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
}
