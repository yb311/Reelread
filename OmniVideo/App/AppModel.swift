import AppKit
import Observation

enum LibraryFilter: Hashable {
    case all, unfinished
    case kind(ContentKind)
    case folder(String)
    case tag(String)
}

enum LibrarySort: String, CaseIterable, Identifiable {
    case added, title, duration
    var id: String { rawValue }
    var title: String {
        switch self {
        case .added: L("最近添加")
        case .title: L("标题")
        case .duration: L("时长")
        }
    }
}

/// What the window is showing, and the actions menus and views share.
@MainActor @Observable
final class AppModel {
    let library: Library
    let settings: AppSettings
    let processor: Processor
    let libraryAssistant: Assistant
    let recorder: Recorder
    let backup: Backup
    let updater = Updater()

    var filter: LibraryFilter? = .all
    var sort: LibrarySort = .added
    var query = ""
    var searchSource: SearchSource?
    var selection: Set<String> = []
    var openID: String?
    /// Where to start when a video is opened from a search result or a citation.
    var openTime: Double?
    var showsLibraryAssistant = false
    var focusSearch = 0
    /// Counts up when Return is pressed in the search field.
    var openFirstHit = 0

    struct PendingImport: Identifiable { let id = UUID(); var urls: [URL] }
    struct ExportRequest: Identifiable { let id = UUID(); var ids: [String] }
    /// `section` is the part of the notes it was asked from.
    struct WatchRequest: Identifiable { let id = UUID(); var item: String; var section: String? }
    var pendingImport: PendingImport?
    var watch: WatchRequest?
    var export: ExportRequest?
    var pendingRemoval: Set<String>?
    var notice: String?
    var showsSetup = false

    init(library: Library, settings: AppSettings, processor: Processor, defaults: UserDefaults = .standard, backups: URL? = nil) {
        recorder = Recorder(defaults: defaults)
        backup = Backup(library: library, defaults: defaults, folder: backups)
        self.library = library
        self.settings = settings
        self.processor = processor
        showsSetup = !settings.isSetUp && !processor.isSetUp
        libraryAssistant = Assistant(scope: Assistant.libraryScope, library: library, settings: settings) { processor.ai(.questions) }
        recorder.finished = { [weak self] in self?.add([($0, self?.settings.defaultMode ?? .both, false)]) }
    }

    static func live() throws -> AppModel {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if let root = env["OMNI_LIBRARY"] {
            // A throwaway library and a stand-in for Gemini, for automated checks.
            let defaults = UserDefaults(suiteName: "ai.omnivideo.mac.debug")!, settings = AppSettings(defaults: defaults, testKey: env["OMNI_API_KEY"] ?? "")
            try Backup.finishRestoring(URL(fileURLWithPath: root))
            let library = try Library(root: URL(fileURLWithPath: root))
            let base = env["OMNI_API_BASE"].flatMap(URL.init(string:))
            // Models are large, so a folder with some that are already there can be given.
            let models = ModelStore(root: env["OMNI_MODELS"].map { URL(fileURLWithPath: $0) } ?? library.root.appendingPathComponent("models"),
                                    machine: env["OMNI_MEMORY"].flatMap(Int.init).map { Machine(chip: Machine.current.chip, memory: $0) } ?? .current)
            let processor = Processor(library: library, settings: settings, models: models) { key in
                var client = GeminiClient(key: key)
                if let base { client.base = base; client.transport.pollInterval = 0.3 }
                return client
            }
            if let base { processor.openAIBase = base; processor.web.pollInterval = 0.3 }
            processor.notifies = false
            return AppModel(library: library, settings: settings, processor: processor, defaults: defaults, backups: URL(fileURLWithPath: root).deletingLastPathComponent().appendingPathComponent("backups"))
        }
        #endif
        try Backup.finishRestoring(Library.defaultRoot)
        let settings = AppSettings()
        let library = try Library(root: Library.defaultRoot)
        return AppModel(library: library, settings: settings, processor: Processor(library: library, settings: settings))
    }

    // MARK: Browsing

    var visibleItems: [MediaItem] {
        let items = library.items.filter { item in
            switch filter ?? .all {
            case .all: true
            case .unfinished: item.status != .ready
            case .kind(let kind): item.kind == kind && item.status == .ready
            case .folder(let id): item.folderID == id
            case .tag(let tag): item.tags.contains(tag)
            }
        }
        return switch sort {
        case .added: items
        case .title: items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .duration: items.sorted { $0.duration > $1.duration }
        }
    }

    var filterTitle: String {
        switch filter ?? .all {
        case .all: L("全部")
        case .unfinished: L("未完成")
        case .kind(let kind): kind.title
        case .folder(let id): library.folders.first { $0.id == id }?.name ?? L("全部")
        case .tag(let tag): "#\(tag)"
        }
    }

    var currentFolder: String? { if case .folder(let id) = filter { id } else { nil } }

    func open(_ id: String, at time: Double? = nil) {
        openTime = time
        openID = id
    }

    func toggle(_ id: String) { selection.formSymmetricDifference([id]) }

    /// What library-wide questions are answered from: the selection, or everything finished.
    var askScope: [MediaItem] {
        let ready = library.items.filter { $0.status == .ready || !$0.overview.isEmpty }
        let chosen = ready.filter { selection.contains($0.id) }
        return chosen.isEmpty ? ready : chosen
    }

    // MARK: Importing

    func chooseFiles(asking: Bool = false) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.prompt = L("导入")
        panel.message = L("选择视频、音频，或整个文件夹。原文件留在原处，不会被复制或改动。")
        guard panel.runModal() == .OK else { return }
        importFiles(panel.urls, asking: asking)
    }

    func importFiles(_ urls: [URL], asking: Bool = false) {
        let results = urls.filter { $0.lastPathComponent.lowercased().hasSuffix(ResultsFile.suffix) }
        let loaded = results.reduce(0) { $0 + ResultsFile.load($1, into: library) }
        let media = library.newMedia(in: urls)
        guard !media.isEmpty else {
            if loaded == 0 { notice = L("没有找到新的视频或音频，可能已经在资料库里了。") }
            return
        }
        if asking || settings.askOnImport {
            pendingImport = PendingImport(urls: media)
        } else {
            add(media.map { ($0, settings.defaultMode, settings.watchesVideos) })
        }
    }

    func add(_ files: [(url: URL, mode: ProcessingMode, watches: Bool)]) {
        for file in files { library.add(file.url, mode: file.mode, folder: currentFolder, watches: file.watches) }
        if case .kind = filter { filter = .all }
        if case .tag = filter { filter = .all }
        processor.kick()
    }

    func confirmRemoval() {
        guard let ids = pendingRemoval else { return }
        processor.stop(ids)
        library.remove(ids)
        selection.subtract(ids)
        if let openID, ids.contains(openID) { self.openID = nil }
        pendingRemoval = nil
    }

    func relink(_ id: String) {
        let panel = NSOpenPanel()
        panel.message = L("找到这个视频现在的位置")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        library.relink(id, to: url)
        if library.item(id)?.status != .ready { processor.enqueue([id]) }
    }

    func reveal(_ item: MediaItem) {
        if let url = library.originalURL(item) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        else { notice = MediaError.missing.localizedDescription }
    }
}
