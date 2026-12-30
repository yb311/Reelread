import Foundation

/// What one request took, as the service itself counted it.
struct Usage: Sendable, Equatable {
    var provider: String
    var model: String
    /// Everything that was sent, including what the service still had in its cache.
    var input = 0
    var cached = 0
    /// Everything that was written, including what was only thought.
    var output = 0
    /// Services that write down speech charge by its length.
    var seconds = 0.0

    /// US dollars, for the models whose prices are known.
    func cost(on day: Date = .now) -> Double? {
        guard let price = Price.of(model, on: day) else { return nil }
        // Beyond this OpenAI charges the whole request differently.
        let isLong = price.long != nil && input > Price.long
        let rate = isLong ? price.long! : price
        return (Double(max(0, input - cached)) * rate.input + Double(cached) * rate.cached + Double(output) * rate.output) / 1_000_000 + seconds / 60 * rate.minute
    }
}

/// US dollars per million tokens, or per minute, as published by Google and OpenAI on 29 December 2026.
struct Price: Sendable {
    var input = 0.0, cached = 0.0, output = 0.0, minute = 0.0
    private var multiplied: [Double]?
    /// For requests longer than `Price.long`.
    var long: Price? { multiplied.map { Price(input: input * $0[0], cached: cached * $0[0], output: output * $0[1]) } }
    static let long = 272_000

    static func of(_ model: String, on day: Date = .now) -> Price? {
        switch model {
        case GeminiModel.hydrogen.rawValue: Price(input: 1.5, cached: 0.075, output: 7.5)
        case GeminiModel.flash.rawValue: day < doubled ? Price(input: 0.75, cached: 0.075, output: 3.75) : Price(input: 1.5, cached: 0.15, output: 7.5)
        case GeminiModel.flashLite.rawValue: Price(input: 0.3, cached: 0.03, output: 2.5)
        case OpenAIModel.astra.rawValue: Price(input: 8, cached: 0.4, output: 40, multiplied: longer)
        case OpenAIModel.sol.rawValue: Price(input: 2, cached: 0.1, output: 10, multiplied: longer)
        case OpenAIModel.terra.rawValue: Price(input: 1, cached: 0.05, output: 5, multiplied: longer)
        case OpenAIModel.luna.rawValue: Price(input: 0.1, cached: 0.01, output: 0.5, multiplied: longer)
        case ModelChoice.openAISpeech.model: Price(minute: 0.0045)
        default: nil
        }
    }

    private static let longer = [2.0, 1.5]
    /// Google's introductory price ends with 2026.
    private static let doubled = DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: .gmt, year: 2027, month: 1, day: 1).date!

    static func text(_ dollars: Double) -> String {
        dollars > 0 && dollars < 0.01 ? L("不到 %@", 0.01.formatted(.currency(code: "USD"))) : dollars.formatted(.currency(code: "USD").precision(.fractionLength(2)))
    }
}

/// Notes down what requests take, for the video or conversation they are made for. Whoever starts
/// the work sets it, and everything below only reports.
struct Meter: Sendable {
    @TaskLocal static var current: Meter?
    /// Empty for what concerns the whole library.
    let item: String
    let db: Database

    static func add(_ usage: Usage) {
        guard let meter = current, usage.input + usage.output > 0 || usage.seconds > 0 else { return }
        try? meter.db.add(usage, for: meter.item)
    }
}

/// What processing will cost, roughly. Built from how much is really sent for a video of that
/// length; what the AI writes varies most.
struct CostEstimate {
    var dollars = 0.0
    /// Services whose prices are not known.
    var unknown: Set<String> = []

    static func + (a: CostEstimate, b: CostEstimate) -> CostEstimate { .init(dollars: a.dollars + b.dollars, unknown: a.unknown.union(b.unknown)) }

    /// `subtitles` and `notes` are who does them, nil for this Mac and programs on it.
    static func processing(_ duration: Double, hasVideo: Bool, mode: ProcessingMode, watches: Bool, subtitles: Usage?, notes: Usage?, watching: String) -> CostEstimate {
        var estimate = CostEstimate()
        func add(_ who: Usage, _ input: Double, _ output: Double, minutes: Bool = false) {
            var usage = who
            if minutes { usage.seconds = duration } else { (usage.input, usage.output) = (Int(input), Int(output)) }
            if let cost = usage.cost() { estimate.dollars += cost } else { estimate.unknown.insert(who.provider) }
        }
        let parts = Double(PartPlan.count(from: 0, to: duration)), share = min(1, 0.25 + 0.75 * duration / parts / PartPlan.length)
        if let subtitles, mode.wantsTranscript || (notes.map { $0.provider != "Gemini" } ?? true) {
            add(subtitles, duration * 25 + 2000, duration * 9, minutes: Price.of(subtitles.model)?.minute ?? 0 > 0)
        }
        if mode.wantsNotes, var writer = notes ?? (watches ? Usage(provider: "Gemini", model: watching) : nil) {
            if watches, hasVideo { writer = Usage(provider: "Gemini", model: watching) }
            let words = duration * 4.5, listens = mode.wantsTranscript ? 0 : duration * 25
            if hasVideo { add(writer, words + parts * (4000 + 8 * 2240 * share), parts * 5000 * share) }
            add(writer, words + listens + duration * (hasVideo ? 3 : 0) + parts * (9000 + (hasVideo ? 22 * 1120 * share : 0)), parts * 22_000 * share)
            // A few stills have something pointed out in them.
            if hasVideo { add(writer, parts * 4 * share * 4500, parts * 4 * share * 1200) }
            if watches, hasVideo { add(writer, Double(WatchPlan(0...max(duration, 1), hasSpeech: true).tokens), 0) }
        }
        return estimate
    }
}
