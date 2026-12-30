import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import Vision

enum MediaError: LocalizedError {
    case missing, unreadable, conversion(String)

    var errorDescription: String? {
        switch self {
        case .missing: L("找不到原文件，可能已被移动或删除。")
        case .unreadable: L("这个文件无法读取，可能已损坏或格式不受支持。")
        case .conversion(let detail): L("格式转换失败：%@", detail)
        }
    }
}

/// Reading media files: metadata, stills, on-screen text and audio. Everything here runs locally.
enum MediaTools {
    struct Info: Sendable {
        var duration: Double
        var hasVideo: Bool
        var hasAudio: Bool
    }

    static let extraExtensions: Set<String> = ["webm", "mkv", "ogg", "oga", "opus", "avi", "flv", "wmv", "ts", "mts"]

    static func isMedia(_ url: URL) -> Bool {
        if extraExtensions.contains(url.pathExtension.lowercased()) { return true }
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .audiovisualContent)
    }

    static func probe(_ url: URL) async throws -> Info {
        let asset = AVURLAsset(url: url)
        guard let (duration, tracks, playable) = try? await asset.load(.duration, .tracks, .isPlayable),
              playable, duration.seconds.isFinite, duration.seconds > 0
        else { throw MediaError.unreadable }
        var hasVideo = false
        for track in tracks where track.mediaType == .video {
            // Cover art in audio files is a video track without a frame rate.
            if let rate = try? await track.load(.nominalFrameRate), rate > 0.1 { hasVideo = true }
        }
        let hasAudio = tracks.contains { $0.mediaType == .audio }
        guard hasVideo || hasAudio else { throw MediaError.unreadable }
        return Info(duration: duration.seconds, hasVideo: hasVideo, hasAudio: hasAudio)
    }

    /// Whether pictures really come out. Some files count as playable and then stay black.
    static func decodes(_ url: URL, _ info: Info) async -> Bool {
        guard info.hasVideo else { return true }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        for part in [0.5, 0.05, 0.9] {
            if (try? await generator.image(at: CMTime(seconds: info.duration * part, preferredTimescale: 600))) != nil { return true }
        }
        return false
    }

    // MARK: Conversion

    /// Converts formats AVFoundation cannot play. Ogg audio is decoded by the system;
    /// everything else by the ffmpeg inside the app.
    static func convert(_ url: URL, to directory: URL, name: String, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        if let audio = try? AVAudioFile(forReading: url), audio.length > 0 {
            let output = directory.appendingPathComponent("\(name).m4a")
            try await Task.detached { try transcodeAudio(audio, to: output) }.value
            return output
        }
        let output = directory.appendingPathComponent("\(name).mp4")
        try await Converter.convert(url, to: output, progress: progress)
        return output
    }

    private static func transcodeAudio(_ input: AVAudioFile, to output: URL) throws {
        try? FileManager.default.removeItem(at: output)
        let format = input.processingFormat
        let file = try AVAudioFile(forWriting: output, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: min(format.sampleRate, 48000),
            AVNumberOfChannelsKey: min(format.channelCount, 2),
        ], commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65536) else { throw MediaError.unreadable }
        while input.framePosition < input.length {
            try Task.checkCancellation()
            try input.read(into: buffer)
            if buffer.frameLength == 0 { break }
            try file.write(from: buffer)
        }
    }

    // MARK: Stills

    private static let gridWidth = 96, gridHeight = 54

    /// Finds the moments worth keeping, then saves a still of each. Knows what is written in the
    /// picture and what is said, so that nothing has to be added later.
    static func extractFrames(from url: URL, duration: Double, itemID: String, screen: [ScreenLine] = [], speech: [TranscriptLine] = [],
                              samples known: [SceneDetector.Sample] = [], to directory: URL,
                              progress: @escaping @Sendable (Double) -> Void) async throws -> [Frame] {
        // Reading the text has usually gone through the whole video already.
        let isComplete = Double(known.count) > duration / SceneDetector.spacing(duration) * 0.8
        let samples = isComplete ? known : try await samples(of: url, duration: duration) { progress(0.6 * $0) }
        let begin = isComplete ? 0 : 0.6
        let limit = stillLimit(duration)
        // While somebody says "look here", and shortly after.
        let cues = speech.filter { StillSelector.pointsAtPicture($0.text) }.map { $0.start...min(max($0.start, duration), $0.end + 4) }
        let text = SceneDetector.meaningful(screen, speech: speech, duration: duration)
        let picks = SceneDetector.pick(samples, text: text, cues: cues, limit: limit)
        guard !picks.isEmpty else { return [] }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Finding the exact picture is slow, so a few are looked for at once.
        return try await withThrowingTaskGroup(of: Frame?.self) { group in
            func start(_ pick: SceneDetector.Pick) {
                group.addTask {
                    try Task.checkCancellation()
                    return try? await still(pick, from: url, itemID: itemID, to: directory)
                }
            }
            var waiting = picks.makeIterator(), frames: [Frame] = [], done = 0
            for _ in 0..<4 { if let pick = waiting.next() { start(pick) } }
            while let frame = try await group.next() {
                try Task.checkCancellation()
                done += 1
                // Two picks may settle on the same moment.
                if let frame, !frames.contains(where: { $0.id == frame.id }) { frames.append(frame) }
                progress(begin + (1 - begin) * Double(done) / Double(picks.count))
                if let pick = waiting.next() { start(pick) }
            }
            return frames.sorted { $0.time < $1.time }
        }
    }

    /// Short videos can be dense, with something new every few seconds. Hours of video get more in
    /// total, so that every part of the notes has pictures to choose from.
    static func stillLimit(_ duration: Double) -> Int { Int(min(max(40, duration / 4), max(240, duration / 25))) }

    private static func samples(of url: URL, duration: Double, progress: (Double) -> Void) async throws -> [SceneDetector.Sample] {
        let spacing = SceneDetector.spacing(duration), scout = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        scout.appliesPreferredTrackTransform = true
        scout.maximumSize = CGSize(width: 384, height: 384)
        let tolerance = CMTime(seconds: spacing / 2, preferredTimescale: 600)
        scout.requestedTimeToleranceBefore = tolerance
        scout.requestedTimeToleranceAfter = tolerance
        let times = stride(from: min(0.5, duration / 2), to: duration, by: spacing).map { CMTime(seconds: $0, preferredTimescale: 600) }
        var samples: [SceneDetector.Sample] = [], seen = 0
        for await result in scout.images(for: times) {
            try Task.checkCancellation()
            seen += 1
            if case .success(_, let image, let actual) = result, let look = look(image) { samples.append(.init(time: actual.seconds, luma: look)) }
            if seen % 10 == 0 { progress(Double(seen) / Double(times.count)) }
        }
        return samples.sorted { $0.time < $1.time }
    }

    /// What `SceneDetector` compares.
    static func look(_ image: CGImage) -> [UInt8]? { luma(image, width: gridWidth, height: gridHeight) }

    /// The samples are a second or more apart, so a pick can fall into a transition. Goes back to
    /// where the picture stands still, as far as it still shows what it was picked for.
    private static func still(_ pick: SceneDetector.Pick, from url: URL, itemID: String, to directory: URL) async throws -> Frame {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1600, height: 1600)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.05, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.05, preferredTimescale: 600)
        let earliest = pick.range?.lowerBound ?? pick.time
        let moments = [2, 1.3, 0.8, 0.4, 0].map { pick.time - $0 }.filter { $0 == pick.time || $0 >= earliest }
        // In the order of the video and in one go: finding the place is what takes long.
        let times = moments.flatMap { [max(0, $0 - 0.2), $0] }.map { CMTime(seconds: $0, preferredTimescale: 600) }
        var before: [UInt8]?, best: (time: Double, image: CGImage, movement: Double)?, n = 0
        for await result in generator.images(for: times) {
            defer { n += 1 }
            guard case .success(_, let image, _) = result, let cells = look(image) else { if n % 2 == 0 { before = nil }; continue }
            guard n % 2 == 1 else { before = cells; continue }
            let isBlank = SceneDetector.isBlank(cells), movement = isBlank ? 2 : before.map { SceneDetector.difference($0, cells) } ?? 1
            // The later the better, unless it moves clearly more than an earlier moment.
            if best == nil || movement < 0.004 || movement * 0.7 <= best!.movement { best = (moments[n / 2], image, movement) }
        }
        guard let best else { throw MediaError.unreadable }
        // Named by time, so that a picture shown from the cache is never a different one.
        let name = "t\(Int(best.time * 100))"
        return try save(best.image, time: best.time, id: "\(itemID)/\(name)", file: "\(name).jpg", in: directory)
    }

    static func capture(from url: URL, at time: Double, id: String, file: String, in directory: URL) async throws -> Frame {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1600, height: 1600)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)
        let image = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
        return try save(image, time: time, id: id, file: file, in: directory)
    }

    private static func save(_ image: CGImage, time: Double, id: String, file: String, in directory: URL) throws -> Frame {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = jpeg(image, quality: 0.82) else { throw MediaError.unreadable }
        try data.write(to: directory.appendingPathComponent(file), options: .atomic)
        return Frame(id: id, time: time, file: file)
    }

    static func luma(_ image: CGImage, width gridWidth: Int, height gridHeight: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: gridWidth * gridHeight)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: gridWidth, height: gridHeight, bitsPerComponent: 8,
                                          bytesPerRow: gridWidth, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: gridWidth, height: gridHeight))
            return true
        }
        return drawn ? pixels : nil
    }

    static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    static func thumbnail(_ url: URL, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ] as CFDictionary)
    }

    // MARK: Samples kept between two runs

    private static func samplesFile(_ directory: URL) -> URL { directory.appendingPathComponent(".samples") }

    /// Written part by part, like the text, so that a pause does not mean decoding again.
    static func keep(_ samples: [SceneDetector.Sample], from start: Double, in directory: URL) throws {
        var data = start > 0 ? (try? Data(contentsOf: samplesFile(directory))) ?? Data() : Data()
        for sample in samples where sample.luma.count == gridWidth * gridHeight {
            withUnsafeBytes(of: sample.time) { data.append(contentsOf: $0) }
            data.append(contentsOf: sample.luma)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: samplesFile(directory), options: .atomic)
    }

    static func keptSamples(in directory: URL) -> [SceneDetector.Sample] {
        guard let data = try? Data(contentsOf: samplesFile(directory)) else { return [] }
        let size = 8 + gridWidth * gridHeight
        return stride(from: 0, to: data.count - data.count % size, by: size).map { at in
            .init(time: data[at..<at + 8].withUnsafeBytes { $0.loadUnaligned(as: Double.self) }, luma: Array(data[at + 8..<at + size]))
        }.sorted { $0.time < $1.time }
    }

    static func forgetSamples(in directory: URL) { try? FileManager.default.removeItem(at: samplesFile(directory)) }

    // MARK: Audio

    struct AudioChunk: Sendable {
        var url: URL
        var start: Double
        var end: Double
        /// Nothing audible, so there is nothing to transcribe.
        var isSilent: Bool
    }

    private static let sampleRate = 16000.0

    struct Sound: Sendable {
        /// Mono, 16 kHz.
        var samples: [Float]
        var start: Double
        var end: Double
        /// Nothing audible, so there is nothing to transcribe.
        var isSilent: Bool
    }

    /// The next stretch of sound. The cut is placed at the quietest moment near the target length
    /// so that words are not split. Returns nil at the end.
    static func sound(from url: URL, start: Double, length: Double, duration: Double) async throws -> Sound? {
        guard start < duration - 0.3 else { return nil }
        let search = 20.0
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return nil }
        // Do not leave a tiny leftover for the last chunk.
        let isLast = duration - start <= length + search * 3
        let wanted = isLast ? duration - start : length + search

        return try await Task.detached {
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48000),
                                           duration: CMTime(seconds: wanted, preferredTimescale: 48000))
            let trackOutput = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
            ])
            reader.add(trackOutput)
            guard reader.startReading() else { throw reader.error ?? MediaError.unreadable }
            var samples: [Float] = []
            samples.reserveCapacity(Int(wanted * sampleRate))
            while let buffer = trackOutput.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
                let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
                let old = samples.count
                samples.append(contentsOf: repeatElement(0, count: count))
                samples.withUnsafeMutableBytes { raw in
                    _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                                                   destination: raw.baseAddress! + old * MemoryLayout<Float>.size)
                }
            }
            if reader.status == .failed { throw reader.error ?? MediaError.unreadable }
            guard !samples.isEmpty else { return nil }

            if !isLast, samples.count > Int(length * sampleRate) {
                samples.removeSubrange(quietest(samples, from: Int(length * sampleRate), window: Int(sampleRate * 0.4))...)
            }
            let end = isLast ? duration : start + Double(samples.count) / sampleRate
            return Sound(samples: samples, start: start, end: end, isSilent: peakLoudness(samples[...]) < 0.0015)
        }.value
    }

    /// The same as a small file, for uploading.
    static func audioChunk(from url: URL, start: Double, length: Double, duration: Double, to output: URL) async throws -> AudioChunk? {
        guard let sound = try await sound(from: url, start: start, length: length, duration: duration) else { return nil }
        return try await Task.detached {
            let samples = sound.samples, count = samples.count
            try? FileManager.default.removeItem(at: output)
            do {
                let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
                let file = try AVAudioFile(forWriting: output, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32000,
                ])
                var position = 0
                while position < count {
                    let n = min(65536, count - position)
                    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
                    buffer.frameLength = AVAudioFrameCount(n)
                    samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress! + position, count: n) }
                    try file.write(from: buffer)
                    position += n
                }
            }
            return AudioChunk(url: output, start: start, end: sound.end, isSilent: sound.isSilent)
        }.value
    }

    /// Stretches of speech of about 10 to 25 seconds, cut at pauses. Longer silences are left out.
    static func phrases(_ samples: [Float]) -> [Range<Int>] {
        let frame = Int(sampleRate / 50), shortest = Int(8 * sampleRate), longest = Int(24 * sampleRate)
        let voiced = voicedFrames(samples[...])
        var phrases: [Range<Int>] = [], at = 0
        while let first = voiced[min(at / frame, voiced.count)...].firstIndex(of: true) {
            let start = max(at, first * frame - Int(0.2 * sampleRate))
            var end = samples.count
            if end - start > longest { end = start + shortest + quietest(Array(samples[(start + shortest)..<(start + longest)]), from: 0, window: Int(sampleRate * 0.3)) }
            // Ends with the last sound in it.
            let last = voiced[(start / frame)..<min(voiced.count, (end + frame - 1) / frame)].lastIndex(of: true) ?? first
            phrases.append(start..<max(start + 1, min(end, (last + 1) * frame + Int(0.2 * sampleRate))))
            at = end
            if at >= samples.count { break }
        }
        return phrases
    }

    /// Which 20 ms are more than background noise.
    static func voicedFrames(_ samples: ArraySlice<Float>) -> [Bool] {
        let frame = Int(sampleRate / 50)
        let loudness = stride(from: samples.startIndex, to: samples.endIndex, by: frame).map { start -> Float in
            let end = min(start + frame, samples.endIndex)
            return (samples[start..<end].reduce(0) { $0 + $1 * $1 } / Float(end - start)).squareRoot()
        }
        guard !loudness.isEmpty else { return [] }
        let floor = max(0.0015, loudness.sorted()[loudness.count * 9 / 10] * 0.12)
        return loudness.map { $0 > floor }
    }

    /// 16 bit, mono, 16 kHz.
    static func wav(_ samples: ArraySlice<Float>) -> Data {
        var data = Data()
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let size = UInt32(samples.count * 2), rate = UInt32(sampleRate)
        data.append(Data("RIFF".utf8)); add(36 + size); data.append(Data("WAVEfmt ".utf8))
        add(UInt32(16)); add(UInt16(1)); add(UInt16(1)); add(rate); add(rate * 2); add(UInt16(2)); add(UInt16(16))
        data.append(Data("data".utf8)); add(size)
        for sample in samples { add(Int16(max(-1, min(1, sample)) * 32767)) }
        return data
    }

    static func quietest(_ samples: [Float], from start: Int, window: Int) -> Int {
        var best = start, bestEnergy = Float.greatestFiniteMagnitude
        var position = start
        while position + window <= samples.count {
            var energy: Float = 0
            for i in position..<(position + window) { energy += samples[i] * samples[i] }
            if energy < bestEnergy { (best, bestEnergy) = (position, energy) }
            position += window / 2
        }
        return best + window / 2
    }

    /// Loudest 100 ms (RMS).
    static func peakLoudness(_ samples: ArraySlice<Float>) -> Float {
        let window = Int(sampleRate / 10)
        var peak: Float = 0
        var position = samples.startIndex
        while position < samples.endIndex {
            let end = min(position + window, samples.endIndex)
            var sum: Float = 0
            for i in position..<end { sum += samples[i] * samples[i] }
            peak = max(peak, (sum / Float(end - position)).squareRoot())
            position = end
        }
        return peak
    }
}
