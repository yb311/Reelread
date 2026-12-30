import AppKit
import VideoToolbox

/// Runs the ffmpeg that comes inside the app, for formats macOS cannot play and for making the
/// small copies "deep watching" uploads. See Scripts/build-ffmpeg.sh.
enum Converter {
    struct Streams {
        var duration = 0.0
        /// Such as "h264 (High), yuv420p(tv, bt709), 1920x1080", nil without a picture.
        var video: String?
        var audio: String?
    }

    static var tool: URL? { Bundle.main.url(forAuxiliaryExecutable: "ffmpeg") }

    static func streams(_ url: URL) async throws -> Streams {
        // Without an output ffmpeg only lists what is inside, and calls that an error.
        let (_, text) = try await run(["-hide_banner", "-i", url.path])
        var result = Streams()
        for line in text.split(separator: "\n") {
            if let range = line.range(of: "Duration: ") {
                result.duration = Timecode.parse(String(line[range.upperBound...].prefix { $0 != "," })) ?? 0
            }
            if result.video == nil, !line.contains("(attached pic)"), let range = line.range(of: "Video: ") { result.video = String(line[range.upperBound...]) }
            if result.audio == nil, let range = line.range(of: "Audio: ") { result.audio = String(line[range.upperBound...]) }
        }
        return result
    }

    /// Makes a copy that macOS can play. Streams it already understands are only put into another
    /// container, which takes seconds and loses nothing.
    static func convert(_ url: URL, to output: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let streams = try await streams(url)
        guard streams.video != nil || streams.audio != nil else { throw MediaError.unreadable }
        // Never leaves half a file behind under the final name.
        let work = output.deletingPathExtension().appendingPathExtension("part.mp4")
        defer { try? FileManager.default.removeItem(at: work) }
        let video = streams.video ?? "", audio = streams.audio ?? ""
        let keepsVideo = (video.hasPrefix("h264") && (video.contains("yuv420p(") || video.contains("yuv420p,")) || video.hasPrefix("hevc")
            || video.hasPrefix("av1") && VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)) && url.pathExtension.lowercased() != "avi"
        let keepsAudio = audio.hasPrefix("aac") || audio.hasPrefix("mp3")
        let input = ["-i", url.path, "-map", "0:V:0?", "-map", "0:a:0?", "-sn", "-dn"]
        let sound = keepsAudio ? ["-c:a", "copy"] : ["-c:a", "aac", "-b:a", "160k", "-ac", "2"]
        if keepsVideo {
            let tag = video.hasPrefix("hevc") ? ["-tag:v", "hvc1"] : []
            let (status, _) = try await run(input + ["-c:v", "copy"] + tag + sound + ["-movflags", "+faststart", work.path], duration: streams.duration, progress: progress)
            if status == 0, let info = try? await MediaTools.probe(work), await MediaTools.decodes(work, info) { return try finish(work, output) }
        }
        #if arch(arm64)
        let quality = ["-q:v", "60"]
        #else
        let quality = ["-b:v", "8M"] // Intel Macs do not support a quality setting.
        #endif
        let (status, detail) = try await run(input + ["-vf", "yadif=deint=interlaced,scale=w='trunc(min(4096,iw)/2)*2':h=-2,format=yuv420p",
                                                      "-c:v", "h264_videotoolbox", "-allow_sw", "1"] + quality + ["-c:a", "aac", "-b:a", "160k", "-ac", "2", "-movflags", "+faststart", work.path],
                                             duration: streams.duration, progress: progress)
        guard status == 0 else { throw MediaError.conversion(String(detail.suffix(300))) }
        try finish(work, output)
    }

    /// A small copy of a part of the video for the AI, which only looks at a few pictures a second.
    static func clip(_ url: URL, start: Double, end: Double, fps: Double, sound: Bool, to output: URL,
                     progress: @escaping @Sendable (Double) -> Void) async throws {
        let (status, detail) = try await run([
            "-hwaccel", "videotoolbox", "-ss", String(start), "-t", String(end - start), "-i", url.path, "-map", "0:V:0"] + (sound ? ["-map", "0:a:0?"] : []) + ["-sn", "-dn",
            "-vf", "fps=\(fps),scale=w='if(gt(iw,ih),-2,min(720,iw))':h='if(gt(iw,ih),min(720,ih),-2)',format=yuv420p", "-c:v", "h264_videotoolbox", "-allow_sw", "1",
            "-b:v", fps > 3 ? "1200k" : "500k", "-g", String(Int(fps * 4)), "-c:a", "aac", "-b:a", "32k", "-ac", "1", "-movflags", "+faststart", output.path,
        ], duration: end - start, progress: progress)
        guard status == 0 else { throw MediaError.conversion(String(detail.suffix(300))) }
    }

    private static func finish(_ work: URL, _ output: URL) throws {
        try? FileManager.default.removeItem(at: output)
        try FileManager.default.moveItem(at: work, to: output)
    }

    private static func run(_ arguments: [String], duration: Double = 0, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> (status: Int32, detail: String) {
        guard let tool else { throw MediaError.conversion("ffmpeg") }
        let process = Process(), errors = Pipe(), output = Pipe()
        process.executableURL = tool
        process.arguments = ["-y", "-nostdin", "-nostats"] + (duration > 0 ? ["-loglevel", "error", "-progress", "pipe:1"] : []) + arguments
        process.standardError = errors
        process.standardOutput = output
        try Task.checkCancellation()
        // Would otherwise go on by itself after the app has quit.
        let quitting = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in process.terminate() }
        defer { NotificationCenter.default.removeObserver(quitting) }
        try process.run()
        let detail = await withTaskCancellationHandler {
            async let text = Task.detached { String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }.value
            await Task.detached {
                while case let data = output.fileHandleForReading.availableData, !data.isEmpty {
                    for line in String(decoding: data, as: UTF8.self).split(separator: "\n") where line.hasPrefix("out_time_us=") {
                        if let time = Double(line.dropFirst(12)), duration > 0 { progress(min(1, max(0, time / 1_000_000 / duration))) }
                    }
                }
                process.waitUntilExit()
            }.value
            return await text
        } onCancel: { process.terminate() }
        try Task.checkCancellation()
        return (process.terminationStatus, detail)
    }
}
