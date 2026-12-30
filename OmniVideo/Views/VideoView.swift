import SwiftUI

enum VideoTab: String, CaseIterable, Identifiable {
    case notes, transcript, stills, review, ask
    var id: String { rawValue }
    var title: String {
        switch self {
        case .notes: L("笔记")
        case .transcript: L("字幕")
        case .stills: L("画面")
        case .review: L("复习")
        case .ask: L("提问")
        }
    }
}

struct VideoView: View {
    let id: String
    @Environment(AppModel.self) private var model
    @Environment(Library.self) private var library
    @Environment(Processor.self) private var processor
    @Environment(AppSettings.self) private var settings
    @State private var document: VideoDocument
    @State private var editor: NoteEditor
    @State private var assistant: Assistant
    @State private var deck: CardDeck
    @State private var player = PlayerController()
    @State private var tab = VideoTab.notes
    @State private var activeLine: String?
    @State private var activeSection: String?
    @State private var follows = true
    @State private var jump = 0
    @State private var isRenaming = false
    @State private var newTitle = ""
    @State private var keyMonitor: Any?
    /// How much of the window the video takes.
    @AppStorage("videoShare") private var share = 0.34
    /// What the buttons under the picture need.
    private static let narrowest: CGFloat = 400
    @Environment(\.windowButtons) private var windowButtons

    init(id: String, model: AppModel) {
        self.id = id
        let document = VideoDocument(id: id, library: model.library)
        _document = State(initialValue: document)
        _editor = State(wrappedValue: NoteEditor(document: document, library: model.library))
        _deck = State(wrappedValue: CardDeck(document: document, library: model.library))
        let processor = model.processor
        _assistant = State(initialValue: Assistant(scope: id, library: model.library, settings: model.settings) { processor.ai(.questions) })
        if document.note == nil {
            _tab = State(initialValue: !document.lines.isEmpty ? .transcript : model.library.item(id)?.mode == .transcriptOnly ? .transcript : .notes)
        }
    }

    var body: some View {
        if let item = library.item(id) {
            VStack(spacing: 0) {
                header(item)
                GeometryReader { proxy in
                    let room = proxy.size.width, width = min(max(Self.narrowest, room * share), room - 420)
                    HStack(spacing: 0) {
                        left(item).frame(width: width)
                        SplitHandle(size: width) { share = min(max(Self.narrowest, $0), room - 420) / room }
                        right(item)
                    }
                }
                .padding(.leading, 20).padding(.trailing, 8).padding(.bottom, 8)
            }
            .navigationTitle(item.title)
            .onAppear { start(item) }
            .onDisappear(perform: stop)
            .onChange(of: library.revisions[id]) {
                document.reload()
                if let item = library.item(id), !player.hasMedia || player.duration != item.duration {
                    player.load(library.playbackURL(item), duration: item.duration, at: player.time)
                }
            }
            .onChange(of: model.openTime) { _, time in if let time { player.seek(time); model.openTime = nil } }
            .background { PositionTracker(player: player, document: document, line: $activeLine, section: $activeSection) }
            .alert(L("重命名"), isPresented: $isRenaming) {
                TextField(L("标题"), text: $newTitle)
                Button(L("好")) {
                    let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !title.isEmpty { library.update(id) { $0.title = title } }
                }
                Button(L("取消"), role: .cancel) {}
            }
        }
    }

    // MARK: Layout

    private func left(_ item: MediaItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottom) {
                if !player.hasMedia {
                    ZStack {
                        Theme.soft
                        VStack(spacing: 10) {
                            EmptyHint(symbol: "film", title: item.hasMedia ? MediaError.missing.localizedDescription : L("没有可播放的文件"),
                                      detail: item.hasMedia ? L("笔记和字幕仍然可以查看。") : "").fixedSize(horizontal: false, vertical: true)
                            if item.hasMedia { Button(L("重新定位原文件…")) { model.relink(id) }.buttonStyle(.soft) }
                        }
                    }
                } else if item.hasVideo {
                    Color.black
                    PlayerSurface(player: player.player)
                } else {
                    Theme.soft
                    Image(systemName: "waveform").font(.system(size: 54, weight: .ultraLight)).foregroundStyle(Theme.muted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                CaptionOverlay(player: player, document: document)
            }
            .aspectRatio(item.hasVideo || !player.hasMedia ? 16 / 9 : 3, contentMode: .fit)
            .clipShape(.rect(cornerRadius: Theme.panel))
            .onTapGesture { player.toggle() }
            .frame(maxWidth: .infinity).layoutPriority(1)

            FilmTimeline(player: player, document: document, itemID: id, activeSection: activeSection).zIndex(1).padding(.top, 18)
            TransportBar(player: player, document: document, captureFrame: item.hasVideo && document.note?.sections.isEmpty == false ? { capture(into: nil) } : nil)
                .padding(.vertical, 16)
                // The volume opens over the timeline.
                .zIndex(2)
            NowPanel(item: item, document: document, player: player, activeSection: activeSection).frame(minHeight: 84)
        }
    }

    private func right(_ item: MediaItem) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Segments(L("内容"), selection: $tab, tabs(item).map { ($0, $0.title) })
                Spacer(minLength: 4)
                if canUndo { IconButton(symbol: "arrow.uturn.backward", title: L("撤销"), action: undo) }
                if tab == .notes || tab == .transcript {
                    ViewThatFits(in: .horizontal) {
                        follow(named: true)
                        follow(named: false)
                    }
                }
            }
            .padding(.leading, 18).padding(.trailing, 16).frame(height: 62)
            ZStack {
                switch tab {
                case .notes:
                    NotesPane(item: item, document: document, editor: editor, activeSection: activeSection, follows: follows && player.isPlaying, jump: jump, seek: seek,
                              capture: item.hasVideo && player.hasMedia ? { capture(into: $0) } : nil)
                case .transcript:
                    TranscriptPane(item: item, document: document, activeLine: activeLine, follows: follows && player.isPlaying, jump: jump, seek: seek) { lines in
                        assistant.quote = lines
                        tab = .ask
                    }
                case .stills: StillsPane(item: item, document: document, seek: seek)
                case .review: CardsPane(item: item, deck: deck, time: { player.time }, seek: seek)
                case .ask: AssistantView(assistant: assistant, items: [item], onSeek: { _, time in seek(time) })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Always at hand, wherever one is reading.
        .overlay(alignment: .bottom) {
            if tab != .ask, tab != .review, document.selection.isEmpty, item.status == .ready { AskField(assistant: assistant, items: [item], prompt: L("问这个视频…")) { tab = .ask } }
        }
        .sheetSurface()
    }

    private func follow(named: Bool) -> some View {
        IconButton(symbol: "dot.viewfinder", title: L("播放时自动滚动到正在讲的地方"), label: named ? L("跟随播放") : nil, isOn: follows) {
            follows.toggle()
            if follows { jump += 1 }
        }
    }

    private func tabs(_ item: MediaItem) -> [VideoTab] { VideoTab.allCases.filter { $0 != .stills || item.hasVideo } }

    private func header(_ item: MediaItem) -> some View {
        HStack(spacing: 8) {
            IconButton(symbol: "chevron.left", title: L("返回资料库"), kind: .soft) { model.openID = nil }.keyboardShortcut("[", modifiers: .command)
                .padding(.leading, windowButtons)
            Text(item.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.middle).padding(.leading, 6).allowsHitTesting(false)
            WindowDragArea()
            Menu {
                ForEach(ContentKind.allCases) { kind in
                    Button { processor.redo(.notes, id, kind: kind) } label: {
                        Label(kind.title, systemImage: item.kind == kind ? "checkmark" : kind.symbol)
                        Text(kind.explanation)
                    }
                }
                Divider()
                Text(L("换版式会重新生成笔记，覆盖你的修改"))
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: item.kind.symbol).font(.system(size: 14, weight: .medium))
                    Text(item.kind.title)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                }
            }
                .flatMenu()
                .id(item.kind)
                .disabled(!item.hasMedia || item.status == .working || item.status == .queued)
                .help(L("笔记版式"))
            Menu {
                Button(L("重命名…")) { newTitle = item.title; isRenaming = true }
                ItemMenu(item: item)
                if let cost = try? library.db.usage(id).compactMap({ $0.usage.cost(on: $0.day) }), !cost.isEmpty { Divider(); Text(L("这个视频已花约 %@", Price.text(cost.reduce(0, +)))) }
            } label: { Image(systemName: "ellipsis").font(.system(size: 15, weight: .medium)) }
                .flatMenu(isSquare: true).help(L("更多")).accessibilityLabel(L("更多"))
            Button { model.export = .init(ids: [id]) } label: { Label(L("导出"), systemImage: "square.and.arrow.up") }.buttonStyle(.main).help(L("导出…"))
        }
        .padding(.leading, 20).padding(.trailing, 14).frame(height: Theme.header)
    }

    // MARK: Actions

    private func seek(_ time: Double) { player.seek(time) }

    private func start(_ item: MediaItem) {
        let position = model.openTime ?? (item.lastPosition < item.duration - 5 ? item.lastPosition : 0)
        model.openTime = nil
        player.load(library.playbackURL(item), duration: item.duration, at: position)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Typing in a field must keep working, and other windows keep their own keys.
            guard event.window?.identifier?.rawValue.hasPrefix("main") == true, event.window?.attachedSheet == nil,
                  event.window?.firstResponder is NSTextView == false, !isWriting,
                  event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return handleUndo(event) }
            switch event.keyCode {
            case 49: player.toggle()
            case 123: player.seek(player.time - 5)
            case 124: player.seek(player.time + 5)
            case 8: settings.showCaptions.toggle()
            default: return event
            }
            return nil
        }
    }

    private func handleUndo(_ event: NSEvent) -> NSEvent? {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .command,
              event.charactersIgnoringModifiers == "z", event.window?.firstResponder is NSTextView == false, !isWriting, canUndo else { return event }
        undo()
        return nil
    }

    /// The notes have their own way back, which only goes through what was written in them.
    private var canUndo: Bool { tab == .notes && document.note != nil ? editor.canUndo : document.canUndo }
    private func undo() { if tab == .notes, document.note != nil { editor.undo() } else { document.undo() } }
    private var isWriting: Bool { tab == .notes && editor.isWriting }

    private func stop() {
        let time = player.time
        library.update(id) { $0.lastPosition = time }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        player.close()
        editor.finish()
    }

    /// Adds the picture on screen to a section of the notes, by default the current one.
    private func capture(into section: String?) {
        guard let target = section ?? activeSection ?? document.note?.sections.first?.id else { return }
        let time = player.time
        Task {
            do {
                let frame = try await document.capture(at: time)
                document.add(frame, to: target)
                tab = .notes
            } catch { model.notice = error.localizedDescription }
        }
    }
}

/// Follows playback without making the whole window redraw ten times a second.
private struct PositionTracker: View {
    let player: PlayerController
    let document: VideoDocument
    @Binding var line: String?
    @Binding var section: String?

    var body: some View {
        Color.clear.onChange(of: player.time, initial: true) { _, time in
            let newLine = Subtitles.index(at: time, in: document.lines).map { document.lines[$0].id }
            if newLine != line { line = newLine }
            let newSection = document.note?.sections.last { $0.start <= time + 0.3 }?.id
            if newSection != section { section = newSection }
        }
    }
}

/// The text in the picture right now, ready to copy.
struct NowPanel: View {
    let item: MediaItem
    let document: VideoDocument
    let player: PlayerController
    let activeSection: String?
    @State private var text = ""
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                // Always in its place, so that nothing jumps while text comes and goes.
                if item.hasVideo {
                    HStack {
                        Text(L("画面上的文字")).font(.label).foregroundStyle(Theme.muted)
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                            copied = true
                        } label: { Label(copied ? L("已复制") : L("复制"), systemImage: copied ? "checkmark" : "square.on.square") }
                            .buttonStyle(.smallQuiet).opacity(text.isEmpty ? 0 : 1).disabled(text.isEmpty)
                    }
                    .frame(height: 28)
                    if text.isEmpty {
                        Text(hint).font(.system(size: 14)).foregroundStyle(Theme.muted)
                    } else {
                        Text(text).font(.system(size: 16)).lineSpacing(6).foregroundStyle(Theme.ink)
                    }
                } else if let section = document.note?.sections.first(where: { $0.id == activeSection }) {
                    Text(section.title).font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(2)
                }
            }
            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(.leading, 18).padding(.trailing, 10).padding(.top, 12).padding(.bottom, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.soft, in: .rect(cornerRadius: Theme.panel))
        .onChange(of: player.time, initial: true) { _, time in show(time) }
        .onChange(of: document.screen) { show(player.time) }
    }

    /// Says why there is nothing, so that it does not look broken.
    private var hint: String {
        if !document.screen.isEmpty { return L("此刻画面上没有文字") }
        return item.status == .working || item.status == .queued ? L("识别完会显示在这里") : L("这个视频里没有识别到文字")
    }

    private func show(_ time: Double) {
        let current = document.screenText(at: time)
        if current != text { text = current; copied = false }
    }
}
