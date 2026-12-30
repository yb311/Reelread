import Foundation
import NaturalLanguage
import SpeakerKit
import WhisperKit

struct SpokenWord: Sendable, Equatable {
    var text: String
    var start: Double
    var end: Double
}

struct SpeakerTurn: Sendable, Equatable {
    var speaker: Int
    var start: Double
    var end: Double
}

protocol SpeechRecognizer: Sendable {
    func words(_ samples: [Float], language: String?, prefersTraditional: Bool, in folders: SpeechEngine.Folders, progress: @escaping @Sendable (Double) -> Void) async throws -> (words: [SpokenWord], language: String)
    func turns(_ samples: [Float], in folders: SpeechEngine.Folders) async throws -> [SpeakerTurn]
    func unload() async
}

/// Turns speech into text on this Mac and tells the voices apart. Works with 16 kHz sound.
actor SpeechEngine: SpeechRecognizer {
    static let shared = SpeechEngine()

    struct Folders: Sendable, Equatable {
        var speech: URL
        var speakers: URL
    }

    private var whisper: WhisperKit?
    private var voices: SpeakerKit?
    private var loaded: Folders?

    /// The first time, macOS adapts the models to the chip, which takes a minute or two.
    func prepare(_ folders: Folders) async throws {
        try await load(folders)
        unload()
    }

    private func load(_ folders: Folders) async throws {
        guard loaded != folders || whisper == nil else { return }
        whisper = try await WhisperKit(WhisperKitConfig(modelFolder: folders.speech.path, tokenizerFolder: folders.speech, verbose: false, logLevel: .none, prewarm: true, load: true, download: false))
        voices = try await SpeakerKit(PyannoteConfig(modelFolder: folders.speakers.path, download: false, load: true, verbose: false))
        loaded = folders
    }

    func unload() { (whisper, voices, loaded) = (nil, nil, nil) }

    // MARK: Words

    func words(_ samples: [Float], language: String?, prefersTraditional: Bool, in folders: Folders, progress: @escaping @Sendable (Double) -> Void) async throws -> (words: [SpokenWord], language: String) {
        try await load(folders)
        guard let whisper else { return ([], "") }
        let spoken: String
        if let language { spoken = language } else { spoken = try await detect(samples, whisper) }
        var options = DecodingOptions(verbose: false, task: .transcribe, language: spoken, skipSpecialTokens: true, wordTimestamps: true, chunkingStrategy: .vad)
        // Left to itself, Whisper often writes Chinese without punctuation.
        if spoken == "zh", let tokenizer = whisper.tokenizer {
            options.promptTokens = tokenizer.encode(text: prefersTraditional ? " 以下是普通話的句子，請加上標點符號。" : " 以下是普通话的句子，请加上标点符号。")
                .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        }
        let watch = Task {
            while !Task.isCancelled {
                progress(whisper.progress.fractionCompleted)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        defer { watch.cancel() }
        let results = try await whisper.transcribe(audioArray: samples, decodeOptions: options)
        try Task.checkCancellation()
        let words = results.flatMap(\.segments).sorted { $0.start < $1.start }.flatMap { $0.words ?? [] }
            .map { SpokenWord(text: $0.word, start: Double($0.start), end: Double($0.end)) }
        return (words, spoken)
    }

    /// Listens in several places, because a recording may open with music or a greeting.
    private func detect(_ samples: [Float], _ whisper: WhisperKit) async throws -> String {
        let window = 30 * 16000
        var votes: [String: Float] = [:]
        for n in 0..<5 {
            let start = max(0, samples.count - window) * n / 4
            let piece = Array(samples[start..<min(samples.count, start + window)])
            if samples.count <= window, n > 0 { break }
            guard MediaTools.peakLoudness(piece[...]) > 0.003 else { continue }
            let found = try await whisper.detectLangauge(audioArray: piece)
            votes[found.language, default: 0] += exp(found.langProbs[found.language] ?? -1)
        }
        return votes.max { $0.value < $1.value }?.key ?? "en"
    }

    // MARK: Speakers

    /// Who speaks when, numbered in the order they are first heard.
    func turns(_ samples: [Float], in folders: Folders) async throws -> [SpeakerTurn] {
        try await load(folders)
        guard let voices else { return [] }
        let result = try await voices.diarize(audioArray: samples)
        var numbers: [Int: Int] = [:]
        return result.segments.sorted { $0.startTime < $1.startTime }.compactMap { segment in
            guard let id = segment.speaker.speakerId else { return nil }
            if numbers[id] == nil { numbers[id] = numbers.count + 1 }
            return SpeakerTurn(speaker: numbers[id]!, start: Double(segment.startTime), end: Double(segment.endTime))
        }
    }
}
