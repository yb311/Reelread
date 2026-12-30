import AppKit
import CryptoKit
import Observation

/// Copies of the library in iCloud Drive. Each one is complete: the database as it was that day, and
/// a list of its pictures, which are kept only once for all of them. The videos themselves are not in it.
@MainActor @Observable
final class Backup {
    struct Snapshot: Identifiable, Hashable, Sendable {
        var url: URL
        var day: Date
        /// The Mac it was made on. Several can share one iCloud Drive.
        var mac: String
        var id: URL { url }
    }

    private(set) var snapshots: [Snapshot] = []
    private(set) var isWorking = false
    var error: String?
    /// A copy is ready and takes the place of the library when the app is opened the next time.
    private(set) var isPrepared = false
    var isOn: Bool { didSet { defaults.set(isOn, forKey: "backsUp"); if isOn { Task { await run() } } } }

    @ObservationIgnored private let library: Library
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private var timer: Task<Void, Never>?

    nonisolated static let kept = 7
    nonisolated static var drive: URL { URL.homeDirectory.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true) }

    init(library: Library, defaults: UserDefaults = .standard, folder: URL? = nil) {
        self.library = library
        self.defaults = defaults
        self.folder = folder ?? Self.drive.appendingPathComponent("Reelread", isDirectory: true)
        isOn = defaults.bool(forKey: "backsUp")
        isPrepared = Self.isPrepared(library.root)
    }

    /// Whether iCloud Drive is in use on this Mac. Looking at its folder alone needs no permission.
    var isAvailable: Bool { FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().path) }

    // MARK: Backing up

    /// Looks every hour whether a day has passed and something has changed.
    func start() {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            while !Task.isCancelled {
                guard let self else { return }
                if isOn, Date.now.timeIntervalSince1970 - defaults.double(forKey: "backedUpAt") > 20 * 3600, state != defaults.string(forKey: "backedUpState"),
                   // Copies of an empty library would push out those that can still help.
                   !library.items.isEmpty { await run() }
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    /// Changes whenever something is written to the library.
    private var state: String {
        ["library.sqlite", "library.sqlite-wal"].map { name in
            let values = try? library.root.appendingPathComponent(name).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return "\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)/\(values?.fileSize ?? 0)"
        }.joined(separator: " ")
    }

    func run() async {
        guard !isWorking else { return }
        guard isAvailable else { error = L("这台 Mac 没有打开 iCloud 云盘。在系统设置里打开后再试。"); return }
        isWorking = true
        error = nil
        let state = state, root = library.root, db = library.db, folder = folder
        do {
            try await Task.detached(priority: .utility) { try Self.save(root, db, to: folder) }.value
            defaults.set(Date.now.timeIntervalSince1970, forKey: "backedUpAt")
            defaults.set(state, forKey: "backedUpState")
        } catch { self.error = L("备份没有完成：%@", error.localizedDescription) }
        isWorking = false
        await look()
    }

    func look() async {
        let folder = folder
        snapshots = await Task.detached { Self.snapshots(in: folder) }.value
    }

    nonisolated static func snapshots(in folder: URL) -> [Snapshot] {
        let list = (try? FileManager.default.contentsOfDirectory(at: folder.appendingPathComponent("copies"), includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return list.compactMap { url in
            let parts = url.lastPathComponent.split(separator: " ", maxSplits: 2).map(String.init)
            guard parts.count >= 2, let day = try? Date(parts[0] + " " + parts[1], strategy: name) else { return nil }
            return Snapshot(url: url, day: day, mac: parts.count > 2 ? parts[2] : "")
        }.sorted { $0.day > $1.day }
    }

    nonisolated static let mac = (Host.current().localizedName ?? "Mac").replacing(/[\/:]/, with: "-")

    /// Folders are named after the moment, down to the second, and the Mac.
    nonisolated private static let name = Date.ISO8601FormatStyle(dateSeparator: .dash, dateTimeSeparator: .space, timeSeparator: .omitted, timeZone: .current).year().month().day().time(includingFractionalSeconds: false)

    /// A picture of the library and the file it is kept in. Size and date tell whether it is still the same.
    struct Picture: Codable, Equatable { var file: String, size: Int, changed: Double }

    nonisolated static func save(_ root: URL, _ db: Database, to folder: URL, on day: Date = .now, mac: String = Backup.mac) throws {
        let files = FileManager.default, copies = folder.appendingPathComponent("copies"), pictures = folder.appendingPathComponent("pictures")
        for url in [copies, pictures] { try files.createDirectory(at: url, withIntermediateDirectories: true) }
        // Made here first, so that iCloud never sees half of it.
        let work = files.temporaryDirectory.appendingPathComponent("reelread-backup-\(UUID().uuidString)")
        defer { try? files.removeItem(at: work) }
        try files.createDirectory(at: work, withIntermediateDirectories: true)
        try db.copy(to: work.appendingPathComponent("library.sqlite"))
        let earlier = snapshots(in: folder).first.flatMap { try? pictureList(of: $0) } ?? [:], there = Set((try? files.contentsOfDirectory(atPath: pictures.path)) ?? [])
        var list: [String: Picture] = [:]
        // What the copy knows, not what has been added since.
        let copy = try Database(url: work.appendingPathComponent("library.sqlite"))
        for (item, file) in try copy.pictures() {
            let path = "\(item)/\(file)", source = root.appendingPathComponent("frames/" + path)
            guard let values = try? source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]), let size = values.fileSize else { continue }
            let changed = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            if let old = earlier[path], old.size == size, old.changed == changed, there.contains(old.file) { list[path] = old; continue }
            let data = try Data(contentsOf: source), name = SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined() + "." + source.pathExtension
            if !there.contains(name) { try data.write(to: pictures.appendingPathComponent(name), options: .atomic) }
            list[path] = Picture(file: name, size: size, changed: changed)
        }
        copy.close()
        for name in ["library.sqlite-wal", "library.sqlite-shm"] { try? files.removeItem(at: work.appendingPathComponent(name)) }
        try JSONEncoder().encode(list).write(to: work.appendingPathComponent("pictures.json"))
        try files.moveItem(at: work, to: copies.appendingPathComponent("\(day.formatted(name)) \(mac)"))
        // Every Mac has its own copies. Pictures go with the last copy that lists them, and only when that is certain:
        // those in no list may belong to a copy another Mac is still sending.
        let all = snapshots(in: folder), old = Array(all.filter { $0.mac == mac }.dropFirst(kept))
        guard !old.isEmpty else { return }
        let lists = try? all.map { (snapshot: $0, files: Set(try pictureList(of: $0).values.map(\.file))) }
        for snapshot in old { try? files.removeItem(at: snapshot.url) }
        guard let lists else { return }
        let gone = lists.filter { old.contains($0.snapshot) }.reduce(into: Set<String>()) { $0.formUnion($1.files) }
        let needed = lists.filter { !old.contains($0.snapshot) }.reduce(into: Set<String>()) { $0.formUnion($1.files) }
        for file in gone.subtracting(needed) { try? files.removeItem(at: pictures.appendingPathComponent(file)) }
    }

    nonisolated private static func pictureList(of snapshot: Snapshot) throws -> [String: Picture] {
        try JSONDecoder().decode([String: Picture].self, from: Data(contentsOf: snapshot.url.appendingPathComponent("pictures.json")))
    }

    // MARK: Restoring

    func prepare(_ snapshot: Snapshot) async {
        guard !isWorking else { return }
        isWorking = true
        error = nil
        let root = library.root, folder = folder
        do {
            try await Task.detached { try Self.prepare(snapshot, from: folder, for: root) }.value
            isPrepared = true
        } catch { self.error = L("没能恢复：%@", error.localizedDescription) }
        isWorking = false
    }

    nonisolated private static func waiting(_ root: URL) -> URL { root.appendingPathComponent("restore", isDirectory: true) }
    nonisolated private static func isPrepared(_ root: URL) -> Bool { FileManager.default.fileExists(atPath: waiting(root).appendingPathComponent("ready").path) }

    /// Puts everything beside the library. Reading a file that is only in iCloud downloads it.
    nonisolated static func prepare(_ snapshot: Snapshot, from folder: URL, for root: URL) throws {
        let files = FileManager.default, target = waiting(root)
        try? files.removeItem(at: target)
        try files.createDirectory(at: target.appendingPathComponent("frames"), withIntermediateDirectories: true)
        do {
            let database = target.appendingPathComponent("library.sqlite")
            try Data(contentsOf: snapshot.url.appendingPathComponent("library.sqlite")).write(to: database)
            let copy = try Database(url: database)
            _ = try copy.items()
            copy.close()
            for (path, picture) in try pictureList(of: snapshot) {
                let place = target.appendingPathComponent("frames/" + path)
                guard place.standardizedFileURL.path.hasPrefix(target.standardizedFileURL.path + "/"), !picture.file.contains("/") else { continue }
                try files.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
                // One picture that is gone is no reason to lose everything else. One that cannot be fetched now, without a connection, is.
                let source = folder.appendingPathComponent("pictures/" + picture.file)
                if files.fileExists(atPath: source.path) { try Data(contentsOf: source).write(to: place) }
            }
            try Data().write(to: target.appendingPathComponent("ready"))
        } catch { try? files.removeItem(at: target); throw error }
    }

    func cancelRestoring() { try? FileManager.default.removeItem(at: Self.waiting(library.root)); isPrepared = false }

    /// Before the library is opened. What was there is kept beside it.
    nonisolated static func finishRestoring(_ root: URL, on day: Date = .now) throws {
        guard isPrepared(root) else { return }
        let files = FileManager.default, target = waiting(root), old = root.appendingPathComponent("before restore " + day.formatted(name), isDirectory: true)
        try files.createDirectory(at: old, withIntermediateDirectories: true)
        for name in ["library.sqlite-wal", "library.sqlite-shm", "library.sqlite", "frames"] {
            let current = root.appendingPathComponent(name), new = target.appendingPathComponent(name)
            // Interrupted halfway, it goes on where it was.
            if ["library.sqlite", "frames"].contains(name), !files.fileExists(atPath: new.path) { continue }
            if files.fileExists(atPath: current.path) { try files.moveItem(at: current, to: old.appendingPathComponent(name)) }
            if files.fileExists(atPath: new.path) { try files.moveItem(at: new, to: current) }
        }
        try files.removeItem(at: target)
    }

    /// Opens the app again once it has quit.
    func reopen() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$2\"", "sh", "\(ProcessInfo.processInfo.processIdentifier)", Bundle.main.bundlePath]
        do { try process.run(); NSApp.terminate(nil) } catch { self.error = error.localizedDescription }
    }
}
