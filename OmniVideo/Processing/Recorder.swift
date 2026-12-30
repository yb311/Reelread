@preconcurrency import AVFoundation
import AppKit
import Observation
@preconcurrency import ScreenCaptureKit

/// Records what is on the screen, what the Mac plays or what the microphone hears into a movie that
/// then becomes a video of the library like any other.
@MainActor @Observable
final class Recorder: NSObject {
    enum Mode: String, CaseIterable, Identifiable { case screen, sound, microphone; var id: String { rawValue } }
    enum State: Equatable { case idle, choosing, recording, finishing }

    private(set) var state = State.idle {
        didSet {
            guard (state == .recording) != (oldValue == .recording) else { return }
            clock?.cancel()
            // Otherwise the screen goes dark in a long meeting, and the recording with it.
            if let awake { ProcessInfo.processInfo.endActivity(awake); self.awake = nil }
            guard state == .recording else { return }
            awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled, mode == .screen ? .idleDisplaySleepDisabled : []], reason: "Recording")
            clock = Task { [weak self] in
                while !Task.isCancelled, let self {
                    seconds = max(0, Date.now.timeIntervalSince(startedAt)).rounded(.down)
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }
    /// How long it has been recording. The menu bar cannot count by itself: a timeline there never comes to rest.
    private(set) var seconds = 0.0
    @ObservationIgnored private var clock: Task<Void, Never>?
    @ObservationIgnored private var awake: (any NSObjectProtocol)?
    private(set) var mode = Mode.screen
    private(set) var startedAt = Date.now
    var error: String?
    /// Records the user as well, for meetings.
    var hearsMicrophone: Bool { didSet { defaults.set(hearsMicrophone, forKey: "recordsMicrophone") } }

    /// Gets the finished file.
    @ObservationIgnored var finished: (URL) -> Void = { _ in }
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private var stream: SCStream?
    @ObservationIgnored private var microphone: AVCaptureSession?
    @ObservationIgnored private var writer: RecordingWriter?
    @ObservationIgnored private let queue = DispatchQueue(label: "ai.omnivideo.recording", qos: .userInitiated)

    init(defaults: UserDefaults = .standard, folder: URL = URL.moviesDirectory.appendingPathComponent("Reelread", isDirectory: true)) {
        (self.defaults, self.folder) = (defaults, folder)
        hearsMicrophone = defaults.object(forKey: "recordsMicrophone") as? Bool ?? true
        super.init()
    }

    var isBusy: Bool { state != .idle }

    // MARK: Starting

    func start(_ mode: Mode) {
        guard state == .idle else { return }
        error = nil
        self.mode = mode
        state = .choosing
        Task {
            if mode == .microphone || hearsMicrophone, await !AVCaptureDevice.requestAccess(for: .audio) {
                // A meeting can still be recorded without oneself.
                if mode == .microphone { return fail(L("没有使用麦克风的权限。可以在系统设置的“隐私与安全性”里打开。")) }
                hearsMicrophone = false
            }
            guard state == .choosing else { return }
            if mode == .microphone { return listen() }
            // The system's own picker, which also is the permission.
            let picker = SCContentSharingPicker.shared
            var options = SCContentSharingPickerConfiguration()
            options.allowedPickerModes = [.singleDisplay, .singleWindow, .singleApplication]
            options.excludedBundleIDs = [Bundle.main.bundleIdentifier].compactMap { $0 }
            picker.defaultConfiguration = options
            picker.add(self)
            picker.isActive = true
            picker.present()
        }
    }

    /// Before anything is recorded.
    func cancel() {
        guard state == .choosing else { return }
        leavePicker()
        state = .idle
    }

    private func newFile() throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let kind = mode == .screen ? L("屏幕录制") : L("录音")
        let day = Date.now.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)", timeZone: .current, calendar: Calendar(identifier: .gregorian)))
        return folder.appendingPathComponent("\(kind) \(day).mov")
    }

    private func record(_ filter: SCContentFilter) {
        guard state == .choosing else { return }
        do {
            let options = SCStreamConfiguration(), showsPicture = mode == .screen
            var size = CGSize(width: filter.contentRect.width * CGFloat(filter.pointPixelScale), height: filter.contentRect.height * CGFloat(filter.pointPixelScale))
            let scale = min(1, 1920 / max(size.width, size.height, 1))
            size = CGSize(width: max(2, (size.width * scale / 2).rounded() * 2), height: max(2, (size.height * scale / 2).rounded() * 2))
            // Without the picture as little as possible of it is made.
            (options.width, options.height) = showsPicture ? (Int(size.width), Int(size.height)) : (2, 2)
            options.minimumFrameInterval = CMTime(value: 1, timescale: showsPicture ? 30 : 1)
            options.queueDepth = 6
            options.capturesAudio = true
            options.excludesCurrentProcessAudio = true
            (options.sampleRate, options.channelCount) = (48_000, 2)
            options.captureMicrophone = hearsMicrophone
            let writer = try RecordingWriter(newFile(), picture: showsPicture ? size : nil, system: true, microphone: hearsMicrophone)
            let stream = SCStream(filter: filter, configuration: options, delegate: self)
            let output = StreamOutput(writer: writer)
            for type in [showsPicture ? .screen : nil, .audio, hearsMicrophone ? .microphone : nil].compactMap({ $0 }) as [SCStreamOutputType] { try stream.addStreamOutput(output, type: type, sampleHandlerQueue: queue) }
            (self.writer, self.stream, streamOutput) = (writer, stream, output)
            Task {
                do {
                    try await stream.startCapture()
                    // Cancelled in the meantime.
                    guard state == .choosing, self.stream === stream else { try? await stream.stopCapture(); return discard(writer) }
                    begin()
                } catch { if self.stream === stream, state == .choosing { fail(error.localizedDescription) } else { discard(writer) } }
            }
        } catch { fail(error.localizedDescription) }
    }

    @ObservationIgnored private var streamOutput: AnyObject?

    private func listen() {
        do {
            guard let device = AVCaptureDevice.default(for: .audio) else { return fail(L("没有找到麦克风。")) }
            let session = AVCaptureSession(), input = try AVCaptureDeviceInput(device: device), sound = AVCaptureAudioDataOutput()
            let writer = try RecordingWriter(newFile(), picture: nil, system: false, microphone: true), output = StreamOutput(writer: writer)
            sound.setSampleBufferDelegate(output, queue: queue)
            guard session.canAddInput(input), session.canAddOutput(sound) else { return fail(L("没有找到麦克风。")) }
            session.addInput(input)
            session.addOutput(sound)
            (self.writer, microphone, streamOutput) = (writer, session, output)
            queue.async { session.startRunning() }
            begin()
        } catch { fail(error.localizedDescription) }
    }

    private func begin() {
        startedAt = .now
        state = .recording
        // Nothing more can be written, for instance because the disk is full.
        writer?.whenFailed { [weak self] in Task { @MainActor in await self?.stop() } }
        defaults.set(writer?.url.path, forKey: "recordingNow")
    }

    private func fail(_ message: String) {
        error = message
        let unfinished = writer
        (stream, microphone, writer, streamOutput) = (nil, nil, nil, nil)
        leavePicker()
        state = .idle
        if let unfinished { discard(unfinished) }
    }

    private func discard(_ writer: RecordingWriter) { Task { _ = await writer.finish(); try? FileManager.default.removeItem(at: writer.url) } }

    private func leavePicker() { SCContentSharingPicker.shared.remove(self); SCContentSharingPicker.shared.isActive = false }

    // MARK: Ending

    func stop() async {
        guard state == .recording, let writer else { return }
        state = .finishing
        if let stream { try? await stream.stopCapture() }
        if let microphone { queue.async { microphone.stopRunning() } }
        leavePicker()
        let result = await writer.finish()
        (stream, microphone, self.writer, streamOutput) = (nil, nil, nil, nil)
        defaults.removeObject(forKey: "recordingNow")
        switch result {
        case .complete: finished(await RecordingWriter.mixed(writer.url))
        case .cutOff:
            finished(await RecordingWriter.mixed(writer.url))
            error = L("录制中途存不下去了，可能是磁盘满了。已经录到的部分保留了下来。")
        case .empty:
            try? FileManager.default.removeItem(at: writer.url)
            error = L("什么都没有录到。")
        }
        state = .idle
    }

    #if DEBUG
    /// Only for looking at it.
    func pretend() { (startedAt, mode, state) = (.now.addingTimeInterval(-754), .screen, .recording) }
    #endif

    /// A recording the app did not get to end is complete up to its last seconds.
    func recover() {
        guard state == .idle, let path = defaults.string(forKey: "recordingNow") else { return }
        defaults.removeObject(forKey: "recordingNow")
        let url = URL(fileURLWithPath: path)
        Task {
            guard let length = try? await AVURLAsset(url: url).load(.duration).seconds, length > 1 else { return }
            finished(await RecordingWriter.mixed(url))
        }
    }
}

extension Recorder: SCContentSharingPickerObserver, SCStreamDelegate {
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in if state == .choosing { leavePicker(); state = .idle } }
    }
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor in if state == .choosing { record(filter) } else if state == .recording { try? await self.stream?.updateContentFilter(filter) } }
    }
    nonisolated func contentSharingPickerStartDidFailWithError(_ error: any Error) { Task { @MainActor in if state == .choosing { fail(error.localizedDescription) } } }
    /// Also when it is ended from the menu bar.
    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) { Task { @MainActor in self.stream = nil; await stop() } }
}

/// Hands on what the system delivers.
private final class StreamOutput: NSObject, SCStreamOutput, AVCaptureAudioDataOutputSampleBufferDelegate {
    let writer: RecordingWriter
    init(writer: RecordingWriter) { self.writer = writer }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            // Without a change on the screen there is a notice, but no picture.
            guard let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
                  let status = info[.status] as? Int, status == SCFrameStatus.complete.rawValue else { return }
            writer.append(buffer, .picture)
        case .audio: writer.append(buffer, .system)
        case .microphone: writer.append(buffer, .microphone)
        @unknown default: break
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) { writer.append(buffer, .microphone) }
}

/// Writes in pieces, so that the file can be played even if the app is cut off.
final class RecordingWriter: @unchecked Sendable {
    enum Track: Hashable { case picture, system, microphone }
    let url: URL
    private let writer: AVAssetWriter
    private var inputs: [Track: AVAssetWriterInput] = [:]
    private let lock = NSLock()
    private var isStarted = false, isEnded = false
    private var last = CMTime.zero
    /// The picture that is on the screen, and until when each track is written.
    private var shown: CMSampleBuffer?
    private var written: [Track: CMTime] = [:]
    private var failed: (@Sendable () -> Void)?

    init(_ url: URL, picture: CGSize?, system: Bool, microphone: Bool) throws {
        self.url = url
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(value: 5, timescale: 1)
        func sound(_ channels: Int) -> AVAssetWriterInput {
            AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: channels * 80_000])
        }
        if let picture {
            inputs[.picture] = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(picture.width), AVVideoHeightKey: Int(picture.height),
                                                                                     AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalDurationKey: 4]])
        }
        if system { inputs[.system] = sound(2) }
        if microphone { inputs[.microphone] = sound(1) }
        for track in [Track.picture, .system, .microphone] {
            guard let input = inputs[track] else { continue }
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw MediaError.unreadable }
            writer.add(input)
        }
        guard writer.startWriting() else { throw writer.error ?? MediaError.unreadable }
    }

    /// Called once, when nothing more can be written.
    func whenFailed(_ action: @escaping @Sendable () -> Void) { lock.withLock { failed = action } }

    func append(_ buffer: CMSampleBuffer, _ track: Track) {
        lock.withLock {
            guard !isEnded, CMSampleBufferDataIsReady(buffer), let input = inputs[track] else { return }
            let time = buffer.presentationTimeStamp
            if !isStarted {
                // Begins with a picture where there is one.
                guard track == .picture || inputs[.picture] == nil else { return }
                writer.startSession(atSourceTime: time)
                isStarted = true
            }
            if track == .picture { shown = buffer } else if let shown, let picture = inputs[.picture], let before = written[.picture], (time - before).seconds >= 1 {
                // While nothing changes on the screen no pictures come, and the writer would wait for one before it
                // saves the sound. A power cut would then take all of it.
                write(shown, at: time, .picture, picture)
            }
            write(buffer, at: time, track, input)
            if writer.status == .failed { failed?(); failed = nil }
        }
    }

    private func write(_ buffer: CMSampleBuffer, at time: CMTime, _ track: Track, _ input: AVAssetWriterInput) {
        guard input.isReadyForMoreMediaData else { return }
        var time = time, sample = buffer
        if let before = written[track], time <= before {
            // Nothing can be written before what is there. A new picture comes right after it, sound is left out.
            guard track == .picture else { return }
            time = before + CMTime(value: 1, timescale: 600)
        }
        if time != buffer.presentationTimeStamp {
            let timing = CMSampleTimingInfo(duration: buffer.duration, presentationTimeStamp: time, decodeTimeStamp: .invalid)
            guard let moved = try? CMSampleBuffer(copying: buffer, withNewTiming: [timing]) else { return }
            sample = moved
        }
        guard input.append(sample) else { return }
        written[track] = time
        last = max(last, time + (buffer.duration.isNumeric ? buffer.duration : .zero))
    }

    enum Result { case complete, cutOff, empty }

    /// If writing failed on the way, what was written until then is still there.
    func finish() async -> Result {
        let hasStarted = lock.withLock { isEnded = true; (failed, shown) = (nil, nil); return isStarted }
        guard hasStarted, writer.status == .writing else {
            if writer.status == .writing { writer.cancelWriting() }
            return hasStarted ? await rest() : .empty
        }
        // The last picture stays until the sound ends.
        writer.endSession(atSourceTime: last)
        inputs.values.forEach { $0.markAsFinished() }
        await writer.finishWriting()
        return writer.status == .completed ? .complete : await rest()
    }

    private func rest() async -> Result {
        let length = try? await AVURLAsset(url: url).load(.duration).seconds
        return (length ?? 0) > 1 ? .cutOff : .empty
    }

    /// The other side and oneself as one sound track, and a plain sound file where there is no picture.
    /// The picture is not touched. If anything goes wrong, the recording is returned as it is.
    static func mixed(_ url: URL) async -> URL {
        let asset = AVURLAsset(url: url)
        guard let sounds = try? await asset.loadTracks(withMediaType: .audio), let pictures = try? await asset.loadTracks(withMediaType: .video), !sounds.isEmpty, sounds.count > 1 || pictures.isEmpty else { return url }
        let target = url.deletingPathExtension().appendingPathExtension(pictures.isEmpty ? "m4a" : "mp4")
        do {
            try? FileManager.default.removeItem(at: target)
            let reader = try AVAssetReader(asset: asset), writer = try AVAssetWriter(outputURL: target, fileType: pictures.isEmpty ? .m4a : .mp4)
            writer.shouldOptimizeForNetworkUse = true
            var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = []
            if let picture = pictures.first {
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: try await picture.load(.formatDescriptions).first)
                pairs.append((AVAssetReaderTrackOutput(track: picture, outputSettings: nil), input))
            }
            let mix = AVAssetReaderAudioMixOutput(audioTracks: sounds, audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
                                                                                      AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
            pairs.append((mix, AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 160_000])))
            for (output, input) in pairs {
                output.alwaysCopiesSampleData = false
                input.expectsMediaDataInRealTime = false
                guard reader.canAdd(output), writer.canAdd(input) else { throw MediaError.unreadable }
                reader.add(output)
                writer.add(input)
            }
            guard reader.startReading(), writer.startWriting() else { throw reader.error ?? writer.error ?? MediaError.unreadable }
            writer.startSession(atSourceTime: .zero)
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let all = DispatchGroup()
                for (n, pair) in pairs.enumerated() {
                    nonisolated(unsafe) let output = pair.0, input = pair.1
                    nonisolated(unsafe) var isDone = false
                    all.enter()
                    input.requestMediaDataWhenReady(on: DispatchQueue(label: "ai.omnivideo.mixing.\(n)")) {
                        while input.isReadyForMoreMediaData, !isDone {
                            if let buffer = output.copyNextSampleBuffer(), input.append(buffer) { continue }
                            isDone = true
                            input.markAsFinished()
                            all.leave()
                        }
                    }
                }
                all.notify(queue: .global()) { done.resume() }
            }
            await writer.finishWriting()
            guard reader.status == .completed, writer.status == .completed else { throw reader.error ?? writer.error ?? MediaError.unreadable }
            try FileManager.default.removeItem(at: url)
            return target
        } catch {
            try? FileManager.default.removeItem(at: target)
            return url
        }
    }
}
