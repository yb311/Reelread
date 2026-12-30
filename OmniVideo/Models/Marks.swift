import AppKit
import Foundation

/// Passages the user has marked, some with a comment, written `^[words](marker: 'comment')`.
enum Marker {
    enum Key: AttributedStringKey { typealias Value = String; static let name = "marker" }

    /// In a comment only what could end it or the line is written differently.
    static func written(_ words: String, _ comment: String) -> String {
        let safe = comment.unicodeScalars.map { c in
            c.isASCII && c != " " && !CharacterSet.alphanumerics.contains(c) ? String(format: "%%%02X", c.value) : String(c)
        }.joined()
        return "^[\(words)](marker: '\(safe)')"
    }

    /// The text in pieces, those that are marked with their comment.
    static func pieces(_ text: String) -> [(text: String, comment: String?)] {
        guard text.contains("^[") else { return [(text, nil)] }
        var out: [(String, String?)] = [], rest = text[...]
        while let match = rest.firstMatch(of: /\^\[((?s).+?)\]\(marker: '([^']*)'\)/) {
            if match.range.lowerBound > rest.startIndex { out.append((String(rest[..<match.range.lowerBound]), nil)) }
            out.append((String(match.1), String(match.2).removingPercentEncoding ?? String(match.2)))
            rest = rest[match.range.upperBound...]
        }
        if !rest.isEmpty || out.isEmpty { out.append((String(rest), nil)) }
        return out
    }

    static func ranges(_ text: String) -> [Range<String.Index>] { text.contains("^[") ? text.ranges(of: /\^\[(?s).+?\]\(marker: '[^']*'\)/) : [] }

    /// Without the marks. The comments stay as words, or go as well.
    static func plain(_ text: String, comments: Bool = true) -> String {
        guard text.contains("^[") else { return text }
        return pieces(text).map { $0.text + (comments && $0.comment?.isEmpty == false ? "（\(L("批注"))：\($0.comment!)）" : "") }.joined()
    }

    /// The way other Markdown programs write it, with the comments as footnotes.
    static func common(_ text: String, footnotes: inout [String]) -> String {
        guard text.contains("^[") else { return text }
        return pieces(text).map { piece in
            guard let comment = piece.comment else { return piece.text }
            if comment.isEmpty { return "==\(piece.text)==" }
            footnotes.append(comment)
            return "==\(piece.text)==[^\(footnotes.count)]"
        }.joined()
    }

    /// Everything marked in the notes, in order.
    struct Passage: Identifiable, Hashable { var id: String, text: String, comment: String, time: Double?, title: String }

    static func passages(_ note: Note) -> [Passage] {
        var out: [Passage] = []
        func add(_ text: String, _ time: Double?, _ title: String) {
            // Marked across bold words or links it is still one passage.
            for piece in pieces(text) where piece.comment != nil {
                out.append(Passage(id: "\(out.count)", text: RichText.runs(piece.text).map(\.text).joined(), comment: piece.comment!, time: time, title: title))
            }
        }
        add(note.overview, nil, "")
        for highlight in note.highlights { add(highlight.text, highlight.time, "") }
        for section in note.sections { add(section.body, section.start, section.title) }
        return out
    }
}

/// Something pointed out in a still: a frame around it or an arrow to it, with a few words. The
/// numbers are shares of the picture's width and height.
struct StillMark: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable, CaseIterable { case box, arrow }
    var kind: Kind
    /// The upper left corner of a frame, or where an arrow begins.
    var x: Double, y: Double
    /// From there to the opposite corner, or to the tip.
    var w: Double, h: Double
    var text = ""
}

enum MarkedStill {
    static let color = CGColor(srgbRed: 1, green: 0.84, blue: 0.04, alpha: 1)
    private static let dark = CGColor(srgbRed: 0.06, green: 0.09, blue: 0.1, alpha: 0.75)

    /// The picture with the marks drawn into it. Same look as in Editor/src/editor.css.
    static func draw(_ marks: [StillMark], on image: CGImage) -> CGImage {
        guard !marks.isEmpty, let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        let width = CGFloat(image.width), height = CGFloat(image.height), unit = max(width, height) / 480
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        context.setLineJoin(.round); context.setLineCap(.round)
        for (n, mark) in marks.enumerated() {
            let start = CGPoint(x: mark.x * width, y: (1 - mark.y) * height), end = CGPoint(x: (mark.x + mark.w) * width, y: (1 - mark.y - mark.h) * height)
            let path = CGMutablePath()
            if mark.kind == .box {
                let box = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y)), corner = min(4 * unit, box.width / 2, box.height / 2)
                path.addRoundedRect(in: box, cornerWidth: corner, cornerHeight: corner)
            } else {
                let angle = atan2(end.y - start.y, end.x - start.x), size = 9 * unit
                path.move(to: start); path.addLine(to: end)
                for side in [-1.0, 1.0] { path.move(to: end); path.addLine(to: CGPoint(x: end.x - size * cos(angle + side * 0.55), y: end.y - size * sin(angle + side * 0.55))) }
            }
            for (color, line) in [(dark, 4.6), (color, 2.4)] { context.addPath(path); context.setStrokeColor(color); context.setLineWidth(line * unit); context.strokePath() }
            let radius = 8 * unit, center = CGPoint(x: min(max(start.x, radius), width - radius), y: min(max(start.y, radius), height - radius))
            context.setFillColor(color)
            context.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: "\(n + 1)", attributes: [.font: NSFont.systemFont(ofSize: 10.5 * unit, weight: .bold), .foregroundColor: NSColor.black]))
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            context.textPosition = CGPoint(x: center.x - bounds.midX, y: center.y - bounds.midY)
            CTLineDraw(line, context)
        }
        return context.makeImage() ?? image
    }
}
