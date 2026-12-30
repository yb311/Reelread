import Foundation

/// Picks which moments of a video are worth keeping as stills.
///
/// A slide or whiteboard is most complete just before it is replaced, so each scene is
/// represented by its last steady sample rather than its first.
enum SceneDetector {
    struct Sample: Sendable {
        var time: Double
        /// Small greyscale thumbnail, row by row.
        var luma: [UInt8]
    }

    struct Pick: Equatable {
        var time: Double
        var length: Double
        /// It may be taken anywhere in here without missing what it is meant to show.
        var range: ClosedRange<Double>?
    }

    /// Share of cells that clearly changed, 0...1.
    static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var changed = 0
        for i in a.indices where abs(Int(a[i]) - Int(b[i])) > 22 { changed += 1 }
        return Double(changed) / Double(a.count)
    }

    static func isBlank(_ luma: [UInt8]) -> Bool {
        guard let low = luma.min(), let high = luma.max() else { return true }
        return high - low < 14
    }

    /// Whether `new` only adds to `old`, like a slide revealing its next bullet.
    static func adds(_ old: [UInt8], _ new: [UInt8]) -> Bool {
        var histogram = [Int](repeating: 0, count: 256)
        for value in old { histogram[Int(value)] += 1 }
        let background = histogram.indices.max { histogram[$0] < histogram[$1] }!
        var changed = 0, content = 0, kept = 0
        for i in old.indices {
            let isChanged = abs(Int(old[i]) - Int(new[i])) > 22
            if isChanged { changed += 1 }
            if abs(Int(old[i]) - background) > 22 {
                content += 1
                if !isChanged { kept += 1 }
            }
        }
        return Double(changed) < 0.4 * Double(old.count) && Double(kept) >= 0.9 * Double(content)
    }

    /// Seconds after which a take without a cut gets another still, if it looks different.
    private static let takeLength = 30.0

    /// Seconds between two samples. Hours of video get fewer, to keep them in memory.
    static func spacing(_ duration: Double) -> Double { min(max(1, duration / 3600), 5) }

    /// Text worth a still: it stays long enough to be read, is more than a scrap, was not on screen
    /// before, and is not a subtitle of what is said.
    static func meaningful(_ text: [ScreenLine], speech: [TranscriptLine], duration: Double) -> [ScreenLine] {
        let spoken = SpokenText(speech)
        // Rows from the top, 0 to 30. Many short lines near the bottom are subtitles, even without a transcript.
        func isLikeSubtitle(_ line: ScreenLine) -> Bool { line.place >= 210 && line.end - line.start < 8 }
        let hasSubtitles = text.filter(isLikeSubtitle).count > max(4, Int(duration / 15))
        var seen: [String: Double] = [:], recent: [(text: String, end: Double)] = []
        let sorted = text.sorted { $0.start < $1.start }, plains = sorted.map { ScreenReader.plain($0.text) }
        /// Text that is still being written: a longer version follows at once. Its last letter is often misread.
        func isUnfinished(_ i: Int) -> Bool {
            let begun = plains[i].dropLast()
            guard begun.count >= 3 else { return false }
            return sorted.indices.dropFirst(i + 1).prefix { sorted[$0].start <= sorted[i].end + 2 }
                .contains { plains[$0].count > plains[i].count && plains[$0].hasPrefix(begun) && abs(sorted[$0].place - sorted[i].place) < 40 }
        }
        return sorted.indices.filter { i in
            let line = sorted[i], plain = plains[i]
            if isUnfinished(i) { return false }
            guard plain.count >= 4 || (plain.count >= 2 && plain.unicodeScalars.allSatisfy { $0.value >= 0x2E80 }), line.end - line.start >= 1.5 else { return false }
            if hasSubtitles, isLikeSubtitle(line) { return false }
            recent.removeAll { line.start - $0.end > 120 }
            defer { seen[plain] = line.end; recent.append((plain, line.end)) }
            // The same words read slightly differently are not new.
            if seen[plain] != nil || recent.contains(where: { ScreenReader.isSame($0.text, plain) }) { return false }
            return !spoken.contains(plain, from: line.start, to: line.end)
        }.map { sorted[$0] }
    }

    /// `text` is what `meaningful` returned, `cues` are the times at which the speaker points at the picture.
    ///
    /// Everything that must be seen is a stretch of time: a line of text while it is there, a state of
    /// the picture while it lasts, what somebody points at. The stills are the fewest moments that
    /// touch every stretch, each as late as possible, when a slide is at its fullest.
    static func pick(_ samples: [Sample], text: [ScreenLine] = [], cues: [ClosedRange<Double>] = [], limit: Int) -> [Pick] {
        guard let first = samples.first else { return [] }
        guard samples.count > 1 else { return [Pick(time: first.time, length: 0)] }

        var steps = [0.0]
        for i in 1..<samples.count { steps.append(difference(samples[i - 1].luma, samples[i].luma)) }
        steps[0] = steps[1]

        var starts = [0]
        for i in 1..<samples.count {
            let sudden = steps[i] > 0.14
            // Slides on the same background differ by little more than their text. That is only a
            // cut when the picture is otherwise standing still.
            let quiet = steps[i] > 0.012 && (i < 2 || steps[i - 1] < 0.006) && (i + 1 >= samples.count || steps[i + 1] < 0.006)
            // Slow changes (writing, typing) that have added up.
            let accumulated = steps[i] < 0.03 && difference(samples[starts.last!].luma, samples[i].luma) > 0.28
            if sudden || quiet || accumulated { starts.append(i) }
        }

        struct Scene {
            var pick: Pick
            var luma: [UInt8]
            var isStill: Bool
            var number: Int
            var range: ClosedRange<Double>
        }
        var scenes: [Scene] = []
        for (n, start) in starts.enumerated() {
            let end = n + 1 < starts.count ? starts[n + 1] : samples.count
            let range = start..<end
            let steady = range.reversed().first { $0 > start && steps[$0] < 0.03 && !isBlank(samples[$0].luma) }
            guard let best = steady ?? range.filter({ !isBlank(samples[$0].luma) }).min(by: { steps[$0] < steps[$1] })
            else { continue }
            let endTime = end < samples.count ? samples[end].time : samples[samples.count - 1].time
            let inside = steps[(start + 1)..<max(end, start + 1)].sorted()
            var scene = Scene(pick: Pick(time: samples[best].time, length: endTime - samples[start].time), luma: samples[best].luma,
                              isStill: !inside.isEmpty && inside[inside.count / 2] < 0.006, number: n,
                              range: samples[start].time...max(samples[start].time, samples[end - 1].time))
            // Cutting back to something just seen adds nothing. People move, so two shots of the
            // same speaker never match as closely as two views of the same slide.
            let tolerance = scene.isStill ? 0.008 : 0.09
            if scenes.suffix(6).contains(where: { $0.isStill == scene.isStill && difference($0.luma, scene.luma) < tolerance }) { continue }
            if let last = scenes.last, last.number == n - 1, last.isStill, scene.isStill, adds(last.luma, scene.luma) {
                scene.pick.length += last.pick.length
                scenes.removeLast()
            }
            // One long take can show many things: cooking, a repair, a walk. Later steps leave out
            // what turns out to be the same.
            if !scene.isStill, scene.pick.length > takeLength * 1.5 {
                var kept = [scene.luma]
                for part in stride(from: samples[start].time, to: endTime, by: takeLength) {
                    let inside = range.filter { samples[$0].time >= part && samples[$0].time < part + takeLength && !isBlank(samples[$0].luma) }
                    guard let calm = inside.min(by: { steps[$0] < steps[$1] }), abs(samples[calm].time - scene.pick.time) > takeLength / 2,
                          kept.allSatisfy({ difference($0, samples[calm].luma) > 0.12 }) else { continue }
                    kept.append(samples[calm].luma)
                    scenes.append(Scene(pick: Pick(time: samples[calm].time, length: min(takeLength, endTime - part)), luma: samples[calm].luma, isStill: false, number: n,
                                        range: part...max(samples[calm].time, min(part + takeLength, endTime))))
                }
            }
            scenes.append(scene)
        }
        scenes.sort { $0.pick.time < $1.pick.time }

        struct Need {
            var range: ClosedRange<Double>
            /// The best moment, at or near the end.
            var time: Double
            var worth: Double
            var scene: Scene?
        }
        /// The last sample in the range in which nothing moves.
        func steady(_ range: ClosedRange<Double>) -> Int? {
            var low = 0, high = samples.count
            while low < high { let mid = (low + high) / 2; if samples[mid].time <= range.upperBound { low = mid + 1 } else { high = mid } }
            var i = low - 1, fallback: Int?
            while i >= 0, samples[i].time >= range.lowerBound {
                if !isBlank(samples[i].luma) {
                    if steps[i] < 0.03 { return i }
                    fallback = fallback ?? i
                }
                i -= 1
            }
            return fallback
        }
        var needs = scenes.map { scene -> Need in
            // Where everything moves, such as rolling credits, one still of the stretch will do.
            guard scene.isStill else { return Need(range: scene.range, time: scene.pick.time, worth: min(scene.pick.length, 20) / 20, scene: scene) }
            // The state lasts for as long as the picture stays about the same.
            let at = samples.firstIndex { $0.time >= scene.pick.time }!, tolerance = 0.004
            var from = at, to = at
            while from > 0, difference(samples[from - 1].luma, scene.luma) < tolerance { from -= 1 }
            while to + 1 < samples.count, difference(samples[to + 1].luma, scene.luma) < tolerance { to += 1 }
            return Need(range: samples[from].time...samples[to].time, time: scene.pick.time, worth: min(scene.pick.length, 20) / 20, scene: scene)
        }
        for line in text {
            // It was last read a little before its end, and may still have been coming in at first.
            let margin = min(0.6, (line.end - line.start) / 4), range = (line.start + margin)...(line.end - margin)
            needs.append(Need(range: range, time: steady(range).map { samples[$0].time } ?? range.upperBound, worth: 2 + min(Double(line.text.count), 60) / 60, scene: nil))
        }
        for cue in cues { if let i = steady(cue) { needs.append(Need(range: cue, time: samples[i].time, worth: 2, scene: nil)) } }
        guard !needs.isEmpty else { return [Pick(time: samples[samples.count / 2].time, length: 0)] }

        var chosen: [(time: Double, worth: Double, length: Double, range: ClosedRange<Double>)] = []
        for need in needs.sorted(by: { ($0.time, $0.range.upperBound) < ($1.time, $1.range.upperBound) }) {
            if let i = chosen.lastIndex(where: { need.range.contains($0.time) }) {
                chosen[i].worth += need.worth
                chosen[i].range = chosen[i].range.clamped(to: need.range)
                chosen[i].length = max(chosen[i].length, need.scene?.pick.length ?? 0)
            } else { chosen.append((need.time, need.worth, need.scene?.pick.length ?? min(need.range.upperBound - need.range.lowerBound, takeLength), need.range)) }
        }
        chosen.sort { $0.time < $1.time }
        let lumas = chosen.map { pick in samples.min { abs($0.time - pick.time) < abs($1.time - pick.time) }!.luma }
        var kept = Array(chosen.indices)
        // Too many: those without new text go first, and of them those that show little and look like what comes before or after.
        func worth(_ i: Int) -> Double {
            let near = [i - 1, i + 1].filter(kept.indices.contains).map { difference(lumas[kept[$0]], lumas[kept[i]]) }.min() ?? 1
            return chosen[kept[i]].worth + near
        }
        var worths = kept.count > max(1, limit) ? kept.indices.map(worth) : []
        while kept.count > max(1, limit) {
            let least = worths.indices.min { worths[$0] < worths[$1] }!
            kept.remove(at: least)
            worths.remove(at: least)
            for i in [least - 1, least] where kept.indices.contains(i) { worths[i] = worth(i) }
        }
        return kept.map { Pick(time: chosen[$0].time, length: chosen[$0].length, range: chosen[$0].range) }
    }
}
