import Foundation

enum Timecode {
    static func string(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let s = Int(seconds)
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }

    /// Accepts `SS`, `MM:SS` or `HH:MM:SS`, each with optional fractions.
    static func parse(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "[]() \n"))
            .replacingOccurrences(of: ",", with: ".")
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var total = 0.0
        for part in parts {
            guard let value = Double(part), value >= 0, value.isFinite else { return nil }
            total = total * 60 + value
        }
        return total
    }

    /// A time that has to lie within `limit` seconds. The AI sometimes writes 3:47 as "03:47:00",
    /// which would otherwise be read as nearly four hours. Nil if it makes no sense at all.
    static func parse(_ raw: String, within limit: Double) -> Double? {
        guard let time = parse(raw) else { return nil }
        guard limit > 0, time > limit + 1 else { return limit > 0 ? min(time, limit) : time }
        let parts = raw.split(separator: ":")
        guard parts.count == 3, let short = parse(parts.prefix(2).joined(separator: ":")), short <= limit + 1 else { return nil }
        return min(short, limit)
    }

    /// `HH:MM:SS,mmm` for SRT, `HH:MM:SS.mmm` for VTT.
    static func subtitle(_ seconds: Double, separator: String) -> String {
        let ms = Int((max(0, seconds) * 1000).rounded())
        return String(format: "%02d:%02d:%02d%@%03d",
                      ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, separator, ms % 1000)
    }

    static func spoken(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 1 { return L("不到 1 分钟") }
        if minutes < 60 { return L("%d 分钟", minutes) }
        return minutes % 60 == 0 ? L("%d 小时", minutes / 60) : L("%d 小时 %d 分", minutes / 60, minutes % 60)
    }
}
