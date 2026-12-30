import CryptoKit
import Foundation
import Observation

/// What the user sees as one download.
enum ModelPack: String, CaseIterable, Identifiable, Sendable {
    case speech, writing
    var id: String { rawValue }
}

/// Downloads the models that suit this Mac and knows which are ready.
@MainActor @Observable
final class ModelStore {
    enum State: Equatable {
        case missing, loading(Double), preparing, ready, failed(String)
        var isBusy: Bool { switch self { case .loading, .preparing: true; default: false } }
    }

    private(set) var states: [ModelPack: State] = [:]
    let machine: Machine
    let root: URL
    @ObservationIgnored private var tasks: [ModelPack: Task<Void, Never>] = [:]
    /// Called when a pack has become usable, or no longer is.
    @ObservationIgnored var changed: () -> Void = {}
    /// Makes a pack ready for its first use. Replaced in tests.
    @ObservationIgnored var prepare: (ModelPack, ModelStore) async throws -> Void = { pack, store in
        if pack == .speech { try await SpeechEngine.shared.prepare(store.speechFolders) }
    }
    /// The second is a copy of the first for countries that cannot reach it. Files are only accepted
    /// with the checksum the app knows, so it does not matter who hands them over.
    @ObservationIgnored var hosts = [URL(string: "https://huggingface.co")!, URL(string: "https://hf-mirror.com")!]

    init(root: URL, machine: Machine = .current) {
        self.root = root
        self.machine = machine
        for pack in ModelPack.allCases { states[pack] = isComplete(pack) ? .ready : .missing }
    }

    static var defaultRoot: URL { Library.defaultRoot.appendingPathComponent("models", isDirectory: true) }

    func models(_ pack: ModelPack) -> [LocalModel] {
        switch pack {
        case .speech: [.speech, .speakers]
        case .writing: machine.writer.map { [$0] } ?? []
        }
    }

    func size(_ pack: ModelPack) -> Int { models(pack).reduce(0) { $0 + $1.size } }
    func isReady(_ pack: ModelPack) -> Bool { states[pack] == .ready }
    func folder(_ model: LocalModel) -> URL { root.appendingPathComponent(model.rawValue, isDirectory: true) }
    var speechFolders: SpeechEngine.Folders { .init(speech: folder(.speech), speakers: folder(.speakers)) }

    /// Written last, and changes with the files the app expects.
    private func seal(_ model: LocalModel) -> URL { folder(model).appendingPathComponent(".complete") }
    private static func mark(_ model: LocalModel) -> String { model.files.map(\.sha256).joined() }

    private func isComplete(_ model: LocalModel) -> Bool {
        (try? String(contentsOf: seal(model), encoding: .utf8)) == Self.mark(model)
            && model.files.allSatisfy { FileManager.default.fileExists(atPath: folder(model).appendingPathComponent($0.name).path) }
    }

    private func isComplete(_ pack: ModelPack) -> Bool {
        let models = models(pack)
        return !models.isEmpty && models.allSatisfy(isComplete)
    }

    // MARK: Downloading

    func download(_ pack: ModelPack) {
        guard tasks[pack] == nil, !isReady(pack), !models(pack).isEmpty else { return }
        states[pack] = .loading(0)
        tasks[pack] = Task {
            // Several GB take a while; the Mac should not fall asleep over it.
            let token = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Downloading a model")
            defer { ProcessInfo.processInfo.endActivity(token) }
            do {
                try await fetch(pack)
                states[pack] = .preparing
                try await prepare(pack, self)
                for model in models(pack) { try Self.mark(model).write(to: seal(model), atomically: true, encoding: .utf8) }
                states[pack] = .ready
            } catch {
                // What has arrived is kept, and continued from next time.
                states[pack] = Task.isCancelled || error is CancellationError ? .missing : .failed(error.localizedDescription)
            }
            tasks[pack] = nil
            if isReady(pack) { changed() }
        }
    }

    func cancel(_ pack: ModelPack) { tasks[pack]?.cancel() }

    func remove(_ pack: ModelPack) {
        tasks[pack]?.cancel()
        for model in models(pack) { try? FileManager.default.removeItem(at: folder(model)) }
        states[pack] = .missing
        changed()
    }

    /// Share of a download that is already here, so that it can say "continue".
    func hasPart(_ pack: ModelPack) -> Bool { models(pack).contains { FileManager.default.fileExists(atPath: folder($0).path) } }

    private func fetch(_ pack: ModelPack) async throws {
        let wanted = models(pack).flatMap { model in model.files.map { (file: $0, url: folder(model).appendingPathComponent($0.name)) } }
        let total = Double(max(1, size(pack)))
        var done = 0
        var missing: [(file: LocalModel.File, url: URL)] = []
        for entry in wanted { if FileManager.default.fileExists(atPath: entry.url.path) { done += entry.file.size } else { missing.append(entry) } }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let needed = missing.reduce(0) { $0 + $1.file.size }
        if let free = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free > 0, Int(free) < needed + 2_000_000_000 {
            throw ModelError.noSpace(needed + 2_000_000_000)
        }
        for (file, url) in missing {
            try Task.checkCancellation()
            let before = done
            try await Self.fetch(file, to: url, from: hosts) { bytes in
                Task { @MainActor in if self.states[pack]?.isBusy == true { self.states[pack] = .loading(Double(before + bytes) / total) } }
            }
            done += file.size
        }
    }

    /// Replaced in tests.
    nonisolated static var connection: URLSessionConfiguration { get { _connection.copy() as! URLSessionConfiguration } set { _connection = newValue } }
    private nonisolated(unsafe) static var _connection = URLSessionConfiguration.ephemeral

    nonisolated static func fetch(_ file: LocalModel.File, to url: URL, from hosts: [URL], progress: @escaping @Sendable (Int) -> Void) async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let part = url.appendingPathExtension("part")
        var problem: Error = ModelError.unreachable
        for attempt in 0..<(hosts.count * 3) {
            let source = hosts[attempt % hosts.count].appendingPathComponent("\(file.repository)/resolve/\(file.revision)/\(file.path)")
            do {
                try await FileDownload(source, to: part, size: file.size, progress: progress).run()
                guard try checksum(part) == file.sha256 else {
                    try? FileManager.default.removeItem(at: part)
                    throw ModelError.damaged
                }
                try? FileManager.default.removeItem(at: url)
                try FileManager.default.moveItem(at: part, to: url)
                return
            } catch {
                try Task.checkCancellation()
                problem = error is URLError ? ModelError.unreachable : error
                try await Task.sleep(for: .seconds(attempt < hosts.count ? 0.2 : 2))
            }
        }
        throw problem
    }

    nonisolated static func checksum(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try autoreleasepool(invoking: { try handle.read(upToCount: 8 << 20) }), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

enum ModelError: LocalizedError {
    case unreachable, damaged, noSpace(Int), didNotStart(String)
    var errorDescription: String? {
        switch self {
        case .unreachable: L("下载中断，请检查网络后继续。已下载的部分会保留。")
        case .damaged: L("下载的文件不完整，请重试。")
        case .noSpace(let bytes): L("磁盘空间不够，需要空出 %@。", Int64(bytes).formatted(.byteCount(style: .file)))
        case .didNotStart(let detail): L("本地模型没能启动：%@", detail)
        }
    }
}

/// One file, continued where it was left off.
private final class FileDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let source: URL, target: URL, size: Int, progress: @Sendable (Int) -> Void
    private var handle: FileHandle?
    private var written = 0, reported = 0
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ source: URL, to target: URL, size: Int, progress: @escaping @Sendable (Int) -> Void) {
        (self.source, self.target, self.size, self.progress) = (source, target, size, progress)
    }

    func run() async throws {
        if !FileManager.default.fileExists(atPath: target.path) { FileManager.default.createFile(atPath: target.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: target)
        self.handle = handle
        defer { try? handle.close() }
        written = Int(try handle.seekToEnd())
        if written > size { try handle.truncate(atOffset: 0); written = 0 }
        guard written < size else { return }
        var request = URLRequest(url: source, timeoutInterval: 60)
        if written > 0 { request.setValue("bytes=\(written)-", forHTTPHeaderField: "Range") }
        let configuration = ModelStore.connection
        configuration.timeoutIntervalForResource = 86_400
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                task.resume()
            }
        } onCancel: { task.cancel() }
        guard written == size else { throw ModelError.unreachable }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse) async -> URLSession.ResponseDisposition {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        do {
            if status == 200, written > 0 { try handle?.truncate(atOffset: 0); written = 0 } // Starts over.
            else if status != 200, status != 206 { failure = ModelError.unreachable; return .cancel }
        } catch { failure = error; return .cancel }
        return .allow
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do { try handle?.write(contentsOf: data) } catch { failure = error; dataTask.cancel(); return }
        written += data.count
        if written - reported > 4_000_000 || written == size { reported = written; progress(written) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let problem = failure ?? error { continuation?.resume(throwing: problem) } else { continuation?.resume() }
        continuation = nil
    }
}
