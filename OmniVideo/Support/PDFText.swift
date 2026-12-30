import AppKit

/// macOS writes PDFs whose Chinese looks right but means something else: 用 is stored as the radical
/// ⽤, and commas, which the system font draws with a special shape, are stored as nothing at all.
/// Such text can neither be found nor copied. The PDF does name every glyph by its number in the
/// font, though, so the font itself can tell which character each one stands for.
enum PDFText {
    /// The same PDF with the meaning of its glyphs corrected. What is drawn does not change: the new
    /// tables are appended the way the PDF format provides for updates.
    static func corrected(_ pdf: Data) -> Data {
        guard let mark = pdf.range(of: Data("startxref".utf8), options: .backwards),
              let start = Int(text(pdf[mark.upperBound...]).split(whereSeparator: \.isWhitespace).first ?? ""), start < mark.lowerBound,
              let trailer = pdf.range(of: Data("trailer".utf8), options: .backwards, in: start..<mark.lowerBound) else { return pdf }
        let table = text(pdf[start..<trailer.lowerBound]).split(whereSeparator: \.isWhitespace)
        // "xref 0 38", then an offset, a generation and a letter for each object.
        guard table.count > 3, table[0] == "xref", table[1] == "0", let count = Int(table[2]), table.count == 3 + count * 3 else { return pdf }
        let offsets = (0..<count).map { table[5 + $0 * 3] == "n" ? Int(table[3 + $0 * 3]) : nil }

        func object(_ number: Int) -> Data? {
            guard offsets.indices.contains(number), let offset = offsets[number], offset < pdf.count,
                  let end = pdf.range(of: Data("endobj".utf8), in: offset..<pdf.count) else { return nil }
            return pdf[offset..<end.lowerBound]
        }

        var out = pdf, places: [(number: Int, offset: Int)] = []
        for number in offsets.indices {
            guard let offset = offsets[number], text(pdf[offset..<min(offset + 200, pdf.count)]).contains("/Type /Font "), let data = object(number) else { continue }
            let font = text(data)
            guard let names = font.firstMatch(of: /\/Differences\s*\[([^\]]*)\]/)?.1, let target = font.firstMatch(of: /\/ToUnicode\s+(\d+)\s+0\s+R/).flatMap({ Int($0.1) }),
                  let name = font.firstMatch(of: /\/BaseFont\s*\/(?:[A-Z]{6}\+)?([^\s\/]+)/)?.1 else { continue }
            let old = object(target).map(entries) ?? [:], characters = characters[String(name)] ?? [:]
            var code = 0, lines: [String] = []
            for word in names.split(whereSeparator: \.isWhitespace) {
                if let first = Int(word) { code = first; continue }
                defer { code += 1 }
                let character = word.hasPrefix("/gid") ? Int(word.dropFirst(4)).flatMap { characters[$0] } : nil
                guard let value = character.map({ hex(String($0)) }) ?? old[code].map(ideograph) else { continue }
                lines.append("<\(String(format: "%02X", code))> <\(value)>")
            }
            guard !lines.isEmpty else { continue }
            let blocks = stride(from: 0, to: lines.count, by: 100).map { start in
                let part = lines[start..<min(start + 100, lines.count)]
                return "\(part.count) beginbfchar\n\(part.joined(separator: "\n"))\nendbfchar\n"
            }.joined()
            let map = """
            /CIDInit /ProcSet findresource begin
            12 dict begin
            begincmap
            /CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def
            /CMapName /Adobe-Identity-UCS def
            /CMapType 2 def
            1 begincodespacerange
            <00> <FF>
            endcodespacerange
            \(blocks)endcmap
            CMapName currentdict /CMap defineresource pop
            end
            end

            """
            places.append((target, out.count))
            out.append(Data("\(target) 0 obj\n<< /Length \(map.utf8.count) >>\nstream\n\(map)endstream\nendobj\n".utf8))
        }
        let dictionary = text(pdf[trailer.upperBound..<mark.lowerBound])
        guard !places.isEmpty, let end = dictionary.range(of: ">>", options: .backwards) else { return pdf }
        let xref = out.count
        var update = "xref\n"
        for place in places.sorted(by: { $0.number < $1.number }) { update += "\(place.number) 1\n\(String(format: "%010d", place.offset)) 00000 n \n" }
        update += "trailer\(dictionary[..<end.lowerBound])/Prev \(start) >>\nstartxref\n\(xref)\n%%EOF\n"
        out.append(Data(update.utf8))
        return out
    }

    /// PDF syntax is a matter of bytes.
    private static func text(_ data: Data) -> String { String(data: data, encoding: .isoLatin1) ?? "" }
    private static func hex(_ text: String) -> String { text.utf16.map { String(format: "%04X", $0) }.joined() }

    /// What the PDF says so far, by code.
    private static func entries(_ object: Data) -> [Int: String] {
        guard let start = object.range(of: Data("stream\n".utf8))?.upperBound, object.count > start - object.startIndex + 2,
              // Without the two bytes that announce the compression.
              let map = try? (object[(start + 2)...] as NSData).decompressed(using: .zlib) as Data else { return [:] }
        var out: [Int: String] = [:]
        for match in text(map).matches(of: /<([0-9a-fA-F]{2})>\s*<([0-9a-fA-F]{2})>\s*<([0-9a-fA-F]+)>/) {
            guard let first = Int(match.1, radix: 16), let last = Int(match.2, radix: 16), first <= last else { continue }
            for code in first...last {
                out[code] = match.3.count == 4 ? Int(match.3, radix: 16).map { String(format: "%04X", $0 + code - first) } : String(match.3)
            }
        }
        return out
    }

    /// The character that shares its shape with a radical.
    private static func ideograph(_ value: String) -> String {
        guard value.count == 4, let number = UInt16(value, radix: 16), (0x2E80...0x2FDF).contains(number), let font = NSFont(name: "PingFangSC-Regular", size: 11),
              let character = characters[font.fontName]?[glyph(number, font)] else { return value }
        return hex(String(character))
    }

    private static func glyph(_ unit: UInt16, _ font: CTFont) -> Int {
        var unit = unit, glyph = CGGlyph()
        CTFontGetGlyphsForCharacters(font, &unit, &glyph, 1)
        return Int(glyph)
    }

    /// Glyph numbers and their characters, for each font the system uses for Chinese.
    private static let characters: [String: [Int: Character]] = {
        // In this order: where several characters share a glyph, the common one counts.
        let units = [0x4E00...0x9FFF, 0x3000...0x30FF, 0xFF01...0xFF5E, 0x20...0x7E, 0x2010...0x2027, 0xA0...0xFF, 0x3400...0x4DBF].flatMap { $0.map(UInt16.init) }
        let marks = Array("，。、；：！？（）《》〈〉「」『』【】〔〕…—～·“”‘’")
        // Marks change their shape with what is next to them.
        let samples = marks.flatMap { a in marks.map { b in "中\(a)\(b)中" } + ["中\(a)中", "\(a)中", "1\(a)1"] }.joined(separator: "\n") as NSString
        var out: [String: [Int: Character]] = [:]
        func add(_ font: CTFont) {
            let name = CTFontCopyPostScriptName(font) as String
            guard out[name] == nil else { return }
            var glyphs = [CGGlyph](repeating: 0, count: units.count), table: [Int: Character] = [:]
            CTFontGetGlyphsForCharacters(font, units, &glyphs, units.count)
            for (unit, glyph) in zip(units, glyphs) where glyph != 0 && table[Int(glyph)] == nil { table[Int(glyph)] = Character(UnicodeScalar(unit)!) }
            out[name] = table
        }
        NSFont(name: "PingFangSC-Regular", size: 11).map { add($0 as CTFont) }
        for size in [9.5, 11, 14, 22] as [CGFloat] {
            for weight in [.regular, .medium, .semibold, .bold] as [NSFont.Weight] {
                for sample in samples.components(separatedBy: "\n") {
                    let line = CTLineCreateWithAttributedString(NSAttributedString(string: sample, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight)]))
                    for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                        let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont, count = CTRunGetGlyphCount(run)
                        add(font)
                        var glyphs = [CGGlyph](repeating: 0, count: count), indices = [CFIndex](repeating: 0, count: count)
                        CTRunGetGlyphs(run, CFRange(), &glyphs)
                        CTRunGetStringIndices(run, CFRange(), &indices)
                        let name = CTFontCopyPostScriptName(font) as String
                        for (glyph, index) in zip(glyphs, indices) where out[name]?[Int(glyph)] == nil { out[name]?[Int(glyph)] = Array(sample)[index] }
                    }
                }
            }
        }
        return out
    }()
}
