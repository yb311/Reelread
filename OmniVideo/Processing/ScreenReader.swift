import AVFoundation
import Vision

/// Reads all text that appears in a video, on this Mac and at no cost. The picture is checked twice
/// a second, and read again with Apple's recognizer whenever it has changed.
enum ScreenReader {
    /// One line as recognized in one picture.
    struct Found: Sendable {
        var text: String
        var confidence: Float
        /// Reading order: rows first, then from left to right.
        var place: Double
    }

    /// Long videos are read in parts of this length.
    static let partLength = 1800.0

    static func step(_ duration: Double) -> Double { duration > 3 * 3600 ? 2 : duration > 2400 ? 1 : 0.5 }

    /// Reads from `start` to the end and hands over each part once it is complete, along with small
    /// copies of the picture for choosing stills. Decoding is what takes long, so it is done once.
    static func read(_ url: URL, duration: Double, from start: Double = 0, progress: @escaping @Sendable (Double) -> Void,
                     save: ([ScreenLine], ClosedRange<Double>, [SceneDetector.Sample]) async throws -> Void) async throws {
        guard duration > start else { return }
        let step = step(duration)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1600, height: 1600)
        let tolerance = CMTime(seconds: step * 0.4, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        let languages = try await languages(generator, duration)
        var from = start
        while from < duration {
            let end = duration - from < partLength * 1.5 ? duration : from + partLength
            let (lines, looks) = try await read(generator, from...end, step: step, spacing: SceneDetector.spacing(duration), languages: languages) { [from] in progress((from + $0 * (end - from)) / duration) }
            try Task.checkCancellation()
            try await save(lines, from...end, looks)
            from = end
        }
    }

    private static func read(_ generator: AVAssetImageGenerator, _ range: ClosedRange<Double>, step: Double, spacing: Double, languages: [String],
                             progress: (Double) -> Void) async throws -> ([ScreenLine], [SceneDetector.Sample]) {
        let length = range.upperBound - range.lowerBound
        let times = stride(from: range.lowerBound + min(0.2, length / 2), to: range.upperBound, by: step).map { CMTime(seconds: $0, preferredTimescale: 600) }
        // Nil means that the picture is still the same.
        var samples: [(time: Double, lines: [Found]?)] = []
        var last: [UInt8] = [], looks: [SceneDetector.Sample] = []
        try await withThrowingTaskGroup(of: (Int, [Found]).self) { group in
            var running = 0
            for await result in generator.images(for: times) {
                try Task.checkCancellation()
                guard case .success(let requested, let image, let actual) = result, let cells = MediaTools.luma(image, width: 160, height: 90) else { continue }
                let changed = last.isEmpty || cells.indices.reduce(0) { $0 + (abs(Int(cells[$1]) - Int(last[$1])) > 18 ? 1 : 0) } > 5
                samples.append((requested.seconds, nil))
                if looks.last.map({ requested.seconds - $0.time > spacing - step * 0.5 }) ?? true, let look = MediaTools.look(image) {
                    looks.append(.init(time: actual.seconds, luma: look))
                }
                if changed {
                    last = cells
                    if running == 3, let (n, lines) = try await group.next() { samples[n].lines = lines; running -= 1 }
                    let index = samples.count - 1
                    group.addTask(priority: .utility) { (index, await recognize(image, languages: languages)) }
                    running += 1
                }
                if samples.count % 10 == 0 { progress(Double(samples.count) / Double(times.count)) }
            }
            for try await (n, lines) in group { samples[n].lines = lines }
        }
        return (lines(samples, step: step, duration: range.upperBound), looks)
    }

    /// Text that stays while one part ends and the next begins is one line. Returns the lines of
    /// the earlier part that go on, with their new end, and those that are really new.
    static func join(_ old: [ScreenLine], _ new: [ScreenLine], at time: Double, step: Double) -> (longer: [(old: ScreenLine, end: Double)], new: [ScreenLine]) {
        var open = old.filter { $0.end >= time - step * 1.6 }, longer: [(ScreenLine, Double)] = []
        let rest = new.filter { line in
            guard line.start <= time + step * 1.6,
                  let i = open.indices.filter({ plain(open[$0].text) == plain(line.text) }).min(by: { abs(open[$0].place - line.place) < abs(open[$1].place - line.place) })
            else { return true }
            longer.append((open.remove(at: i), line.end))
            return false
        }
        return (longer, rest)
    }

    // MARK: Recognizing

    private static let latin = ["en-US", "es-ES", "fr-FR", "de-DE", "it-IT", "pt-BR"]
    private static let all = ["zh-Hans", "en-US", "zh-Hant", "ja-JP", "ko-KR"]

    /// Reading a video without Chinese, Japanese or Korean as if it had some turns drawings into
    /// made-up characters, so a few pictures decide first.
    private static func languages(_ generator: AVAssetImageGenerator, _ duration: Double) async throws -> [String] {
        let times = (0..<16).map { CMTime(seconds: (Double($0) + 0.5) / 16 * duration, preferredTimescale: 600) }
        var asian = 0, letters = 0
        for await result in generator.images(for: times) {
            try Task.checkCancellation()
            guard case .success(_, let image, _) = result else { continue }
            for line in await recognize(image, languages: all) where line.confidence >= 0.3 {
                let count = line.text.unicodeScalars.filter(isAsian).count
                // Drawings are misread as short runs of a few characters repeated over and over.
                if count > 0, Set(line.text).count >= 4 { asian += count }
                letters += line.text.unicodeScalars.filter { $0.properties.isAlphabetic && !isAsian($0) }.count
            }
        }
        return asian * 12 > letters ? all : latin
    }

    private static func isAsian(_ c: Unicode.Scalar) -> Bool { c.value >= 0x2E80 && c.properties.isAlphabetic }

    /// Requests time out now and then while the Neural Engine is busy with speech. That is not the
    /// same as finding nothing, so they are made again. Only to be called through `Waiting`.
    static func perform(_ requests: [VNRequest], on image: CGImage) {
        for attempt in 0..<6 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.3 * Double(attempt)) }
            if (try? VNImageRequestHandler(cgImage: image).perform(requests)) != nil, requests.allSatisfy({ $0.results != nil }) { return }
        }
    }

    static func recognize(_ image: CGImage, languages: [String]) async -> [Found] {
        await Waiting.run(.utility) { autoreleasepool {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = languages
            // Detection would bring back the languages that were ruled out.
            request.automaticallyDetectsLanguage = languages == all
            perform([request], on: image)
            return (request.results ?? []).compactMap { result in
                guard let best = result.topCandidates(1).first else { return nil }
                let text = tidy(best.string)
                // Correct lines of Chinese and formulas often score only 0.3; so do stray marks,
                // which are left out later because they do not stay.
                guard text.contains(where: { $0.isLetter || $0.isNumber }), best.confidence >= (languages == all ? 0.29 : 0.45) else { return nil }
                if text.count == 1, best.confidence < 0.9 { return nil }
                // Rows of small figures or marks.
                if text.count > 3, Set(text).count < 3, !text.contains(where: \.isNumber) { return nil }
                return Found(text: text, confidence: best.confidence, place: ((1 - result.boundingBox.maxY) * 30).rounded() * 10 + result.boundingBox.minX)
            }
        } }
    }

    /// Marks at either end that belong to the drawing, such as the dot of a town on a map.
    private static func tidy(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: " •·●○■□*_|~^`«»").union(.newlines))
    }

    // MARK: Following lines through time

    private struct Track {
        var start: Double, end: Double
        var seen = 0, place = 0.0, best: Float = 0
        var versions: [String: Float] = [:]

        /// Text that is being written grows, so the longest version counts if the others are part of it.
        var text: String {
            let ranked = versions.max { ($0.value, $0.key) < ($1.value, $1.key) }!.key
            let longest = versions.filter { $0.value >= 0.9 }.keys.max { $0.count < $1.count } ?? ranked
            return ScreenReader.plain(longest).contains(ScreenReader.plain(ranked)) ? longest : ranked
        }
    }

    /// Joins what was read in each picture to lines with a beginning and an end.
    static func lines(_ samples: [(time: Double, lines: [Found]?)], step: Double, duration: Double) -> [ScreenLine] {
        var open: [Track] = [], done: [Track] = []
        for sample in samples.sorted(by: { $0.time < $1.time }) {
            guard let found = sample.lines else {
                for i in open.indices where sample.time - open[i].end < step * 0.6 { open[i].end = sample.time + step / 2; open[i].seen += 1 }
                continue
            }
            // A line may be missed in a single picture without having gone.
            done += open.filter { sample.time - $0.end > step * 1.6 }
            open.removeAll { sample.time - $0.end > step * 1.6 }
            var taken = Set<Int>()
            for line in found {
                let match = open.indices.filter { !taken.contains($0) && isSame(open[$0].text, line.text) }
                    .min { abs(open[$0].place - line.place) < abs(open[$1].place - line.place) }
                if match == nil { open.append(Track(start: max(0, sample.time - step / 2), end: 0)) }
                let i = match ?? open.count - 1
                taken.insert(i)
                open[i].end = sample.time + step / 2
                open[i].seen += 1
                open[i].place = line.place
                open[i].best = max(open[i].best, line.confidence)
                open[i].versions[line.text, default: 0] += line.confidence
            }
        }
        done += open
        let kept = done.filter { track in
            if track.seen > 1 { return true }
            // Something read once is only trusted when it is certain and not a piece of a line
            // that is just coming or going.
            guard track.best >= 0.9, track.text.count > 2 else { return false }
            let text = plain(track.text)
            return !done.contains { $0.seen > 1 && $0.start < track.end + 1 && $0.end > track.start - 1 && (plain($0.text).contains(text) || similarity(plain($0.text), text) > 0.6) }
        }
        return kept.map { ScreenLine(start: $0.start, end: min($0.end, duration), place: $0.place, text: $0.text) }
            .sorted { ($0.start, $0.place) < ($1.start, $1.place) }
    }

    static func plain(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }

    static func isSame(_ a: String, _ b: String) -> Bool {
        let a = plain(a), b = plain(b)
        if a == b { return true }
        guard a.contains(where: \.isLetter), b.contains(where: \.isLetter) else { return false }
        let (short, long) = a.count < b.count ? (a, b) : (b, a)
        // Being written, letter by letter.
        if short.count > 2, long.hasPrefix(short) { return true }
        // A different number is a different line.
        return a.filter(\.isNumber) == b.filter(\.isNumber) && similarity(a, b) >= 0.8
    }

    /// 1 for equal texts, 0 for texts with nothing in common.
    static func similarity(_ a: String, _ b: String) -> Double {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty, !b.isEmpty else { return a.count == b.count ? 1 : 0 }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var corner = row[0]
            row[0] = i
            for j in 1...b.count {
                let next = min(row[j] + 1, row[j - 1] + 1, corner + (a[i - 1] == b[j - 1] ? 0 : 1))
                corner = row[j]
                row[j] = next
            }
        }
        return 1 - Double(row[b.count]) / Double(max(a.count, b.count))
    }
}

extension [ScreenLine] {
    func showing(at time: Double) -> [ScreenLine] { filter { $0.start <= time && time < $0.end }.sorted { $0.place < $1.place } }

    /// For the AI: every line once, without subtitles burned into the picture that repeat the speech.
    /// Times count from `offset`.
    func listed(besides speech: [TranscriptLine], limit: Int, offset: Double = 0) -> String {
        var recent: [String: Double] = [:], result = "", count = 0
        let spoken = SpokenText(speech)
        for line in self {
            let text = ScreenReader.plain(line.text)
            defer { recent[text] = line.end }
            if let last = recent[text], line.start - last < 60 { continue }
            if spoken.contains(text, from: line.start, to: line.end) { continue }
            let entry = "[\(Timecode.string(line.start - offset))-\(Timecode.string(line.end - offset))] \(line.text)\n"
            result += entry
            count += entry.count
            if count > limit { break }
        }
        return result
    }
}
