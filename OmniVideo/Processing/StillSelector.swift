import CoreGraphics
import CoreText
import Foundation
import Vision

/// A still the AI gets, and whether it needs all its detail.
struct ChosenStill: Codable, Hashable, Sendable {
    var id: String
    var isDetailed: Bool
}

/// Decides which stills are worth sending. This Mac first judges what each one adds; the AI then
/// looks at them side by side, reads along, and picks. Only its picks are sent in full detail to
/// write the notes, so tokens are spent on pictures that mean something.
enum StillSelector {
    /// Up to this many are simply all sent.
    static let fewEnough = 12
    /// Shown side by side for one part.
    static let maxCandidates = 180
    static let maxChosen = 60

    struct Candidate: Sendable {
        var frame: Frame
        /// Seconds the picture stays, roughly.
        var hold: Double
        /// Text that was not on an earlier still and is not simply read out.
        var newText: String
        /// The speaker points at the picture around this time.
        var isPointedAt = false
        /// Hardly more than somebody's face.
        var isPerson = false
        /// What the picture looks like, for comparing.
        var look: [Float] = []

        /// Small print, tables and code are lost at a lower resolution.
        var isDetailed: Bool { newText.count >= 150 }
    }

    // MARK: Judging on this Mac

    static func candidates(_ frames: [Frame], screen: [ScreenLine], speech: [TranscriptLine], directory: URL, from start: Double) -> [Candidate] {
        let spoken = SpokenText(speech), cues = speech.filter { pointsAtPicture($0.text) }
        var seen = Set<String>(), previous = start
        return frames.map { frame in
            var fresh: [String] = []
            for line in screen.showing(at: frame.time) {
                let text = ScreenReader.plain(line.text)
                guard text.count > 1, seen.insert(text).inserted, !spoken.contains(text, from: line.start, to: line.end) else { continue }
                fresh.append(line.text)
            }
            // A still closes its scene, so the scene began about where the still before it was taken.
            let began = previous
            previous = frame.time
            var candidate = Candidate(frame: frame, hold: frame.time - began, newText: fresh.joined(separator: " / "))
            candidate.isPointedAt = cues.contains { $0.start < frame.time + 2 && $0.end > max(began, frame.time - 20) }
            autoreleasepool {
                guard let image = MediaTools.thumbnail(directory.appendingPathComponent(frame.file), maxPixels: 640) else { return }
                let look = VNGenerateImageFeaturePrintRequest(), faces = VNDetectFaceRectanglesRequest()
                ScreenReader.perform([look, faces], on: image)
                if let print = look.results?.first, print.elementType == .float {
                    candidate.look = print.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                }
                let largest = (faces.results ?? []).map { $0.boundingBox.width * $0.boundingBox.height }.max() ?? 0
                candidate.isPerson = largest > 0.02 && candidate.newText.count < 12
            }
            return candidate
        }
    }

    private static let cues = ["看这", "看一下", "看到", "如图", "图中", "图上", "这张", "这个图", "这幅", "画面", "屏幕", "表格", "这一页", "这页", "左边", "右边", "上面这", "下面这", "这里有",
                               "look at", "as you can see", "you can see", "you see here", "shown here", "this slide", "this chart", "this graph", "this diagram", "this picture", "this image", "this table",
                               "on the screen", "on the left", "on the right", "over here", "right here", "como ves", "como pueden ver", "se ve", "esta imagen", "este gráfico", "en pantalla"]

    static func pointsAtPicture(_ text: String) -> Bool {
        let text = text.lowercased()
        return cues.contains { text.contains($0) }
    }

    static func distance(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var sum: Float = 0
        for i in a.indices { sum += (a[i] - b[i]) * (a[i] - b[i]) }
        return Double(sum.squareRoot())
    }

    /// The most valuable stills that also differ from each other, in order of time. Leaves out those
    /// that add nothing, even when there would be room.
    static func best(_ all: [Candidate], limit: Int, dropsRepeats: Bool = true) -> [Candidate] {
        guard let first = all.first, let last = all.last else { return [] }
        let spacing = max(1, (last.frame.time - first.frame.time) / Double(max(1, limit)))
        var nearest = [Double](repeating: 1, count: all.count), gap = [Double](repeating: .infinity, count: all.count)
        var left = Set(all.indices), chosen: [Int] = []
        func value(_ i: Int) -> Double {
            let c = all[i]
            // Slides of one design look alike, but new text makes each of them new.
            let isNew = max(min(nearest[i] / 0.6, 1), min(Double(c.newText.count) / 20, 1))
            let worth = 1 + min(Double(c.newText.count), 200) / 100 + (c.isPointedAt ? 1 : 0) + min(c.hold, 30) / 60 - (c.isPerson ? 0.7 : 0)
            // Spread out, so that no stretch is left without a picture.
            return worth * isNew + 0.6 * min(gap[i] / (spacing * 2), 1)
        }
        while chosen.count < limit, let next = left.max(by: { (value($0), -$0) < (value($1), -$1) }) {
            left.remove(next)
            chosen.append(next)
            for i in left {
                nearest[i] = min(nearest[i], distance(all[i].look, all[next].look))
                gap[i] = min(gap[i], abs(all[i].frame.time - all[next].frame.time))
            }
            if dropsRepeats { left = left.filter { nearest[$0] >= 0.25 || all[$0].newText.count >= 4 || all[$0].isPointedAt } }
        }
        return chosen.sorted().map { all[$0] }
    }

    // MARK: Showing them side by side

    /// Nine stills to a sheet (ten when they are upright), each with its id and time below it.
    static func sheets(_ candidates: [Candidate], directory: URL, offset: Double) -> [Data] {
        guard let first = candidates.lazy.compactMap({ MediaTools.thumbnail(directory.appendingPathComponent($0.frame.file), maxPixels: 64) }).first else { return [] }
        let isUpright = first.height > first.width
        let columns = isUpright ? 5 : 3, rows = isUpright ? 2 : 3
        let tile = isUpright ? CGSize(width: 380, height: 640) : CGSize(width: 640, height: 360), label: CGFloat = 34
        return stride(from: 0, to: candidates.count, by: columns * rows).compactMap { start in
            autoreleasepool {
                let page = Array(candidates[start..<min(start + columns * rows, candidates.count)])
                let used = (page.count + columns - 1) / columns
                let size = CGSize(width: tile.width * CGFloat(columns), height: (tile.height + label) * CGFloat(used))
                guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
                context.fill(CGRect(origin: .zero, size: size))
                context.interpolationQuality = .high
                for (n, candidate) in page.enumerated() {
                    let x = tile.width * CGFloat(n % columns), y = size.height - (tile.height + label) * CGFloat(n / columns + 1)
                    if let image = MediaTools.thumbnail(directory.appendingPathComponent(candidate.frame.file), maxPixels: 640) {
                        let scale = min((tile.width - 6) / CGFloat(image.width), tile.height / CGFloat(image.height))
                        let fitted = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                        context.draw(image, in: CGRect(x: x + (tile.width - fitted.width) / 2, y: y + label + (tile.height - fitted.height) / 2, width: fitted.width, height: fitted.height))
                    }
                    let text = NSAttributedString(string: "C\(start + n + 1)   \(Timecode.string(candidate.frame.time - offset))", attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica-Bold" as CFString, 26, nil),
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
                    ])
                    context.textPosition = CGPoint(x: x + 10, y: y + 8)
                    CTLineDraw(CTLineCreateWithAttributedString(text), context)
                }
                return context.makeImage().flatMap { MediaTools.jpeg($0, quality: 0.7) }
            }
        }
    }
}

/// Finds out whether text is also spoken around the time it is shown.
struct SpokenText {
    private let lines: [TranscriptLine]
    private let plain: [String]
    private let longest: Double

    init(_ speech: [TranscriptLine]) {
        lines = speech.sorted { $0.start < $1.start }
        plain = lines.map { ScreenReader.plain($0.text + $0.translation) }
        longest = lines.map { $0.end - $0.start }.max() ?? 0
    }

    /// `text` as given by `ScreenReader.plain`. Very short text says too little to tell.
    func contains(_ text: String, from start: Double, to end: Double) -> Bool {
        guard text.count > 5 else { return false }
        // Only what is said around that time, or hours of material would take minutes to compare.
        var i = Subtitles.index(at: start - 3 - longest, in: lines) ?? 0
        while i < lines.count, lines[i].start < end + 3 {
            if lines[i].end > start - 3, plain[i].contains(text) || (plain[i].count > 5 && text.contains(plain[i])) || ScreenReader.similarity(plain[i], text) > 0.75 { return true }
            i += 1
        }
        return false
    }
}
