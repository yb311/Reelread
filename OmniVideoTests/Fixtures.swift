import AppKit
import AVFoundation
@testable import OmniVideo

/// Test media made on the fly, so no binary files are stored in the repository.
enum Fixtures {
    static func folder() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("omni-tests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// One slide after another, `seconds` each.
    static func slides(_ texts: [String], seconds: Double, to url: URL) async throws {
        let size = CGSize(width: 1280, height: 720)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        let fps = 10
        for n in 0..<Int(Double(texts.count) * seconds) * fps {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            let index = min(texts.count - 1, Int(Double(n) / Double(fps) / seconds))
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            CVPixelBufferLockBaseAddress(buffer!, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer!), width: 1280, height: 720, bitsPerComponent: 8,
                                    bytesPerRow: CVPixelBufferGetBytesPerRow(buffer!), space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            let dark = index % 2 == 1
            context.setFillColor(CGColor(gray: dark ? 0.12 : 0.96, alpha: 1))
            context.fill(CGRect(origin: .zero, size: size))
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            (texts[index] as NSString).draw(in: CGRect(x: 90, y: 60, width: 1100, height: 560), withAttributes: [
                .font: NSFont.systemFont(ofSize: 64, weight: .semibold), .foregroundColor: dark ? NSColor.white : NSColor.black])
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: CMTimeScale(fps)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
    }

    /// Tone with a silent gap at `gap`.
    static func tone(seconds: Double, gap: ClosedRange<Double>? = nil, amplitude: Float = 0.3, to url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * 16000))!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) {
            let t = Double(i) / 16000
            buffer.floatChannelData![0][i] = gap?.contains(t) == true ? 0 : amplitude * sinf(Float(t * 440 * 2 * .pi))
        }
        try file.write(from: buffer)
    }

    /// The same video over and over, without encoding it again.
    static func loop(_ url: URL, until length: Double, types: [AVMediaType] = [.video, .audio], to output: URL) async throws {
        let mix = AVMutableComposition(), asset = AVURLAsset(url: url), duration = try await asset.load(.duration)
        for type in types {
            let source = try await asset.loadTracks(withMediaType: type)[0]
            let track = mix.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)!
            var time = CMTime.zero
            while time.seconds < length {
                try track.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: source, at: time)
                time = time + duration
            }
        }
        try await AVAssetExportSession(asset: mix, presetName: types == [.audio] ? AVAssetExportPresetAppleM4A : AVAssetExportPresetPassthrough)!.export(to: output, as: types == [.audio] ? .m4a : .mp4)
    }

    /// Puts sound under a silent video.
    static func combine(_ video: URL, _ audio: URL, to output: URL) async throws {
        let mix = AVMutableComposition()
        for (url, type) in [(video, AVMediaType.video), (audio, .audio)] {
            let asset = AVURLAsset(url: url)
            let track = try await asset.loadTracks(withMediaType: type)[0]
            let duration = try await asset.load(.duration)
            try mix.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)!
                .insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: track, at: .zero)
        }
        try await AVAssetExportSession(asset: mix, presetName: AVAssetExportPresetHighestQuality)!.export(to: output, as: .mp4)
    }
}

/// Answers Gemini requests in-process.
final class FakeGemini: URLProtocol {
    nonisolated(unsafe) static var handler: (URLRequest, Data) -> (Int, [String: String], Any) = { _, _ in (500, [:], [:]) }
    nonisolated(unsafe) static var log: [String] = []
    private static let lock = NSLock()

    static func client() -> GeminiClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeGemini.self]
        return GeminiClient(key: "test-key", transport: AITransport(provider: "Gemini", session: URLSession(configuration: configuration), pollInterval: 0.02))
    }

    static func ai() -> AI { AI(client: client(), model: "notes") }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var bytes = [UInt8](repeating: 0, count: 65536)
            while case let n = stream.read(&bytes, maxLength: bytes.count), n > 0 { body.append(contentsOf: bytes[0..<n]) }
            stream.close()
        }
        Self.lock.lock()
        Self.log.append("\(request.httpMethod!) \(request.url!.path)")
        let (status, headers, json) = Self.handler(request, body)
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: json))
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension Fixtures {
    /// Two seconds of VP9 in WebM, recorded by a browser. macOS cannot make these.
    static let webm = Data(base64Encoded: """
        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
        """)!
}
