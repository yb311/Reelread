import AppKit
import Observation

/// The user's collection: what is in it, and where its files live.
@MainActor @Observable
final class Library {
    private(set) var items: [MediaItem] = []
    private(set) var folders: [Folder] = []
    /// Goes up whenever an item's frames, transcript or notes change on disk.
    private(set) var revisions: [String: Int] = [:]
    var problem: String?
    /// Something worth telling that is not a problem.
    var notice: String?

    @ObservationIgnored let db: Database
    @ObservationIgnored let root: URL

    /// Keeps the app's first name, so libraries made before it was renamed are still found.
    static var defaultRoot: URL {
        URL.applicationSupportDirectory.appendingPathComponent("OmniVideo AI", isDirectory: true)
    }

    init(root: URL) throws {
        self.root = root
        for name in ["frames", "media"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        db = try Database(url: root.appendingPathComponent("library.sqlite"))
        items = try db.items()
        folders = try db.folders()
    }

    func item(_ id: String?) -> MediaItem? { items.first { $0.id == id } }

    /// Runs a database write and shows a problem instead of losing it silently.
    func attempt(_ body: () throws -> Void) {
        do { try body() } catch { problem = error.localizedDescription }
    }

    func update(_ id: String, _ change: (inout MediaItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items[index]
        change(&item)
        guard item != items[index] else { return }
        items[index] = item
        attempt { try db.save(item) }
    }

    func touch(_ id: String) { revisions[id, default: 0] += 1 }

    // MARK: Files

    func framesDirectory(_ id: String) -> URL { root.appendingPathComponent("frames/\(id)", isDirectory: true) }
    func frameURL(_ frame: Frame, of itemID: String) -> URL { framesDirectory(itemID).appendingPathComponent(frame.file) }
    var mediaDirectory: URL { root.appendingPathComponent("media", isDirectory: true) }

    /// A playable copy made because macOS cannot open the original's format.
    func convertedURL(_ id: String) -> URL? {
        ["mp4", "m4a"].map { mediaDirectory.appendingPathComponent("\(id).\($0)") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Finds the original even after it was moved or renamed.
    func originalURL(_ item: MediaItem) -> URL? {
        guard item.hasMedia else { return nil }
        if FileManager.default.fileExists(atPath: item.path) { return URL(fileURLWithPath: item.path) }
        guard let bookmark = item.bookmark else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        update(item.id) {
            $0.path = url.path
            if stale { $0.bookmark = try? url.bookmarkData() }
        }
        return url
    }

    func playbackURL(_ item: MediaItem) -> URL? { convertedURL(item.id) ?? originalURL(item) }

    func relink(_ id: String, to url: URL) {
        update(id) {
            $0.path = url.path
            $0.bookmark = try? url.bookmarkData()
        }
        touch(id)
    }

    // MARK: Adding and removing

    /// Files directly given, plus media found inside given folders. Skips what is already in the library.
    func newMedia(in urls: [URL]) -> [URL] {
        let known = Set(items.map(\.path))
        var found: [URL] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants])
                for case let file as URL in files ?? .init() where MediaTools.isMedia(file) { found.append(file) }
            } else if MediaTools.isMedia(url) {
                found.append(url)
            }
        }
        var seen = known
        return found.map(\.standardizedFileURL).filter { seen.insert($0.path).inserted }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    @discardableResult
    func add(_ url: URL, mode: ProcessingMode, folder: String?, watches: Bool = false) -> String {
        var item = MediaItem(title: url.deletingPathExtension().lastPathComponent, path: url.path)
        item.bookmark = try? url.bookmarkData()
        item.mode = mode
        item.folderID = folder
        item.fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Int64.init) ?? 0
        insert(item)
        if watches, mode.wantsNotes { attempt { try db.save(Checkpoint(watch: .whole), for: item.id) } }
        return item.id
    }

    func insert(_ item: MediaItem) {
        items.insert(item, at: 0)
        attempt { try db.save(item) }
    }

    /// Removes the library entry and everything made from it. The original file is not touched.
    func remove(_ ids: Set<String>) {
        for id in ids {
            attempt {
                try db.deleteItem(id)
                items.removeAll { $0.id == id }
                try? FileManager.default.removeItem(at: framesDirectory(id))
                if let copy = convertedURL(id) { try? FileManager.default.removeItem(at: copy) }
            }
        }
    }

    // MARK: Folders and tags

    @discardableResult
    func addFolder(_ name: String) -> Folder {
        let folder = Folder(name: name)
        attempt { try db.save(folder); folders = try db.folders() }
        return folder
    }

    func renameFolder(_ id: String, to name: String) {
        attempt { try db.save(Folder(id: id, name: name)); folders = try db.folders() }
    }

    func deleteFolder(_ id: String) {
        attempt {
            try db.deleteFolder(id)
            folders = try db.folders()
            items = try db.items()
        }
    }

    var tags: [(name: String, count: Int)] {
        Dictionary(items.flatMap(\.tags).map { ($0, 1) }, uniquingKeysWith: +)
            .map { (name: $0.key, count: $0.value) }
            .sorted { ($1.count, $0.name) < ($0.count, $1.name) }
    }
}
