import SwiftUI

struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @Environment(Library.self) private var library
    @Environment(Processor.self) private var processor
    @Environment(\.windowButtons) private var windowButtons
    @FocusState private var searchFocused: Bool

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            if library.items.isEmpty {
                WindowDragArea().frame(height: Theme.header)
                WelcomeView()
            } else {
                header
                if model.query.trimmingCharacters(in: .whitespaces).isEmpty { grid } else { SearchResults() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(library.items.isEmpty ? "Reelread" : model.filterTitle)
        .onChange(of: model.focusSearch, initial: true) { if model.focusSearch > 0 { searchFocused = true; model.focusSearch = 0 } }
    }

    private var header: some View {
        @Bindable var model = model
        return HStack(spacing: 8) {
            Text(model.filterTitle).font(.system(size: 24, weight: .bold)).foregroundStyle(Theme.ink).lineLimit(1)
                .padding(.leading, windowButtons).layoutPriority(1)
            WindowDragArea()
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.muted)
                TextField(L("搜索说过的话、出现过的画面"), text: $model.query).textFieldStyle(.plain).font(.system(size: 13.5)).focused($searchFocused)
                    .onExitCommand { model.query = ""; searchFocused = false }
                    .onSubmit { model.openFirstHit += 1 }
                if !model.query.isEmpty { IconButton(symbol: "xmark", title: L("清除"), size: 10) { model.query = "" }.padding(.trailing, -8) }
            }
            .padding(.horizontal, 14).frame(height: 38)
            .background(Theme.soft, in: .rect(cornerRadius: 9))
            .contentShape(.rect).onTapGesture { searchFocused = true }
            .frame(minWidth: 130, idealWidth: 330, maxWidth: 330)
            Menu {
                Picker(L("排序"), selection: $model.sort) { ForEach(LibrarySort.allCases) { Text($0.title).tag($0) } }.pickerStyle(.inline)
                Divider()
                Button(L("全选")) { model.selection = Set(model.visibleItems.map(\.id)) }
            } label: { Image(systemName: "arrow.up.arrow.down").font(.system(size: 14, weight: .medium)) }
                .flatMenu(isSquare: true).help(L("排序")).accessibilityLabel(L("排序"))
            IconButton(symbol: "bubble.left", title: L("向整个资料库提问"), isOn: model.showsLibraryAssistant) { model.showsLibraryAssistant.toggle() }
            Menu {
                Button(L("导入并选择处理方式…")) { model.chooseFiles(asking: true) }
                Section(L("录制")) { RecordMenu(recorder: model.recorder) }
            } label: { Label(L("导入"), systemImage: "plus") } primaryAction: { model.chooseFiles() }
                .flatMenu(.main, height: 38).help(L("导入视频或音频"))
        }
        .padding(.leading, 30).padding(.trailing, 20).frame(height: 68)
    }

    private var grid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !processor.isSetUp { SetupNotice() }
                if model.visibleItems.isEmpty {
                    EmptyHint(symbol: "rectangle.dashed", title: L("这里还没有视频"), detail: L("把文件拖进窗口就能添加。")).frame(height: 320)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250, maximum: 400), spacing: 22, alignment: .top)], alignment: .leading, spacing: 28) {
                    ForEach(model.visibleItems) { ItemCard(item: $0) }
                }
            }
            .padding(.horizontal, 30).padding(.top, 12).padding(.bottom, model.selection.isEmpty ? 30 : 100)
        }
        .overlay(alignment: .bottom) { if !model.selection.isEmpty { SelectionBar() } }
    }
}

struct WelcomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(Processor.self) private var processor

    var body: some View {
        VStack(spacing: 26) {
            VStack(spacing: 10) {
                Text(L("看懂画面，听懂声音")).font(.system(size: 34, weight: .bold)).foregroundStyle(Theme.ink)
                Text(L("放进任何视频或录音，得到带截图的笔记、字幕，以及能搜到每一句话和每个画面的资料库。"))
                    .font(.system(size: 14)).foregroundStyle(Theme.muted).multilineTextAlignment(.center).lineSpacing(4).frame(maxWidth: 430)
            }
            Button { model.chooseFiles() } label: {
                VStack(spacing: 10) {
                    Image(systemName: "plus").font(.system(size: 18, weight: .semibold)).foregroundStyle(Theme.onInk)
                        .frame(width: 42, height: 42).background(Theme.ink, in: .rect(cornerRadius: Theme.radius)).padding(.bottom, 4)
                    Text(L("拖到这里，或点击选择文件")).font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.ink)
                    Text(L("原文件留在原处，不会被复制或改动")).font(.system(size: 12)).foregroundStyle(Theme.muted)
                }
                .frame(width: 460, height: 190)
                .background(Theme.soft, in: .rect(cornerRadius: 12))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            Menu { RecordMenu(recorder: model.recorder) } label: { Label(L("或者直接录制会议、网课或口述"), systemImage: "record.circle") }.flatMenu()
            RecordPanel().frame(width: 260)
            if !processor.isSetUp { SetupNotice().frame(width: 460) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(30)
    }
}

// MARK: - Card

struct ItemCard: View {
    let item: MediaItem
    @Environment(AppModel.self) private var model
    @Environment(Library.self) private var library
    @Environment(Processor.self) private var processor
    @State private var hovering = false
    @State private var strip: [Frame] = []
    @State private var scrub: Frame?

    var body: some View {
        let selected = model.selection.contains(item.id)
        VStack(alignment: .leading, spacing: 11) {
            cover(selected)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(2)
                subtitle
            }
        }
        .contentShape(.rect)
        .onTapGesture {
            if NSEvent.modifierFlags.contains(.command) || !model.selection.isEmpty { model.toggle(item.id) } else { model.open(item.id) }
        }
        .onHover { inside in
            hovering = inside
            if inside, strip.isEmpty { strip = (try? library.db.frames(item.id)) ?? [] }
            if !inside { scrub = nil }
        }
        .onChange(of: library.revisions[item.id]) { strip = [] }
        .draggable(item.id)
        .contextMenu { ItemMenu(item: item) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { model.open(item.id) }
    }

    private func cover(_ selected: Bool) -> some View {
        Color.clear.aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let file = scrub?.file ?? item.coverFrame {
                    StillImage(url: library.framesDirectory(item.id).appendingPathComponent(file))
                } else {
                    ZStack {
                        Theme.raised
                        Image(systemName: item.hasVideo ? "film" : "waveform").font(.system(size: 30, weight: .light)).foregroundStyle(Theme.muted)
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if item.duration > 0 {
                    Text(Timecode.string(scrub?.time ?? item.duration)).font(.timecode).foregroundStyle(.white)
                        .padding(.horizontal, 8).frame(height: 22).background(Color(white: 0.04).opacity(0.72), in: .rect(cornerRadius: 5)).padding(10)
                }
            }
            .overlay(alignment: .bottom) {
                if let activity = processor.activity, activity.itemID == item.id { ProgressLine(fraction: activity.fraction).environment(\.colorScheme, .dark).padding(8).background(.black.opacity(0.45)) }
            }
            .overlay(alignment: .topLeading) {
                if hovering || !model.selection.isEmpty {
                    Button { model.toggle(item.id) } label: {
                        Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.white.opacity(selected ? 1 : 0))
                            .frame(width: 26, height: 26)
                            .background(selected ? Color(red: 0.063, green: 0.086, blue: 0.098) : .black.opacity(0.28), in: .rect(cornerRadius: 6))
                            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.9), lineWidth: 1.5) }
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain).padding(10).accessibilityLabel(L("选择"))
                }
            }
            .clipShape(.rect(cornerRadius: Theme.radius))
            .overlay { if selected { RoundedRectangle(cornerRadius: Theme.radius + 5).strokeBorder(Theme.ink, lineWidth: 2.5).padding(-5.5) } }
            // Moving across the cover flips through the video's key moments.
            .overlay {
                GeometryReader { proxy in
                    Color.clear.contentShape(.rect).onContinuousHover { phase in
                        if case .active(let point) = phase, strip.count > 1 {
                            scrub = strip[min(strip.count - 1, max(0, Int(point.x / proxy.size.width * CGFloat(strip.count))))]
                        }
                    }
                }
                .allowsHitTesting(model.selection.isEmpty)
                .padding(.top, 40)
            }
    }

    @ViewBuilder private var subtitle: some View {
        let activity = processor.activity?.itemID == item.id ? processor.activity : nil
        Group {
            if let activity {
                Text(activity.stage)
            } else {
                switch item.status {
                case .ready: Label(item.kind.title, systemImage: item.kind.symbol)
                case .queued, .working: Label(processor.isPaused ? L("已暂停") : L("排队中"), systemImage: "clock")
                case .needsKey: Label(L("等待设置 AI"), systemImage: "gearshape")
                case .stopped: Label(L("已停止"), systemImage: "stop.circle")
                case .failed: Label(item.error ?? L("处理失败"), systemImage: "exclamationmark.triangle").foregroundStyle(Theme.bad).help(item.error ?? "")
                }
            }
        }
        .font(.system(size: 12.5)).foregroundStyle(Theme.muted).lineLimit(1).labelStyle(CompactLabel())
    }
}

struct CompactLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) { configuration.icon.imageScale(.small); configuration.title }
    }
}

/// Everything that can be done with one video, shared by the card and the open video.
struct ItemMenu: View {
    let item: MediaItem
    @Environment(AppModel.self) private var model
    @Environment(Library.self) private var library
    @Environment(Processor.self) private var processor
    @Environment(AppSettings.self) private var settings

    var body: some View {
        let isBusy = item.status == .working || item.status == .queued
        if model.openID == nil {
            Button(L("打开")) { model.open(item.id) }
            Button(model.selection.contains(item.id) ? L("取消选择") : L("选择")) { model.toggle(item.id) }
            Divider()
        }
        if isBusy {
            Button(L("停止处理")) { processor.stop([item.id]) }
        } else if item.hasMedia {
            if item.status != .ready { Button(L("继续处理")) { processor.enqueue([item.id]) } }
            Menu(L("重新生成")) {
                Button(L("笔记")) { processor.redo(.notes, item.id) }
                Button(L("字幕")) { processor.redo(.transcript, item.id) }
                if item.hasVideo { Button(L("画面文字")) { processor.redo(.screenText, item.id) } }
                Button(L("字幕翻译")) { settings.captionContent = .both; processor.redo(.translation, item.id) }
                Button(L("全部重做")) { processor.redo(.everything, item.id) }
            }
            if item.hasVideo, item.status == .ready { Button(L("深度看视频…")) { model.watch = .init(item: item.id) } }
        }
        Menu(L("移到文件夹")) {
            Button(L("不放进文件夹")) { library.update(item.id) { $0.folderID = nil } }
            Divider()
            ForEach(library.folders) { folder in Button(folder.name) { library.update(item.id) { $0.folderID = folder.id } } }
        }
        Divider()
        Button(L("导出…")) { model.export = .init(ids: [item.id]) }
        if item.hasMedia {
            Button(L("在访达中显示")) { model.reveal(item) }
            Button(L("重新定位原文件…")) { model.relink(item.id) }
        }
        Divider()
        Button(L("从资料库移除…"), role: .destructive) { model.pendingRemoval = [item.id] }
    }
}

struct SelectionBar: View {
    @Environment(AppModel.self) private var model
    @Environment(Library.self) private var library
    @Environment(Processor.self) private var processor

    var body: some View {
        HStack(spacing: 2) {
            Text(L("已选 %d 个", model.selection.count)).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1).fixedSize().padding(.trailing, 10)
            // Everything keeps its name where there is room for it.
            ViewThatFits(in: .horizontal) {
                actions
                actions.environment(\.hidesTitles, true)
            }
            IconButton(symbol: "xmark", title: L("取消选择"), size: 13, kind: .soft) { model.selection = [] }.padding(.leading, 6)
        }
        .padding(.leading, 20).padding(.trailing, 8).frame(height: 50)
        .floating()
        .padding(.horizontal, 12).padding(.bottom, 22)
    }

    private var actions: some View {
        HStack(spacing: 2) {
            Button { model.selection = Set(model.visibleItems.map(\.id)) } label: { Label(L("全选"), systemImage: "checklist") }.help(L("全选"))
            Button { model.showsLibraryAssistant = true } label: { Label(L("提问"), systemImage: "bubble.left") }.help(L("提问"))
            Menu {
                Button(L("不放进文件夹")) { move(nil) }
                Divider()
                ForEach(library.folders) { folder in Button(folder.name) { move(folder.id) } }
            } label: { Label(L("移到文件夹"), systemImage: "folder") }.flatMenu().help(L("移到文件夹"))
            Button { model.export = .init(ids: Array(model.selection)) } label: { Label(L("导出"), systemImage: "square.and.arrow.up") }.help(L("导出"))
            if unfinished.isEmpty == false { Button { processor.enqueue(unfinished) } label: { Label(L("继续处理"), systemImage: "play") }.help(L("继续处理")) }
            Button { model.pendingRemoval = model.selection } label: { Label(L("移除"), systemImage: "trash") }.help(L("移除"))
        }
        .buttonStyle(.quiet).fixedSize()
    }

    private var unfinished: Set<String> {
        Set(library.items.filter { model.selection.contains($0.id) && [.failed, .stopped, .needsKey].contains($0.status) }.map(\.id))
    }

    private func move(_ folder: String?) {
        for id in model.selection { library.update(id) { $0.folderID = folder } }
    }
}

// MARK: - Search

struct SearchResults: View {
    @Environment(AppModel.self) private var model
    @Environment(Library.self) private var library
    @State private var hits: [SearchHit] = []
    @State private var frames: [String: [Frame]] = [:]

    private struct Key: Equatable { var query: String; var source: SearchSource? }

    var body: some View {
        @Bindable var model = model
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                Segments(L("范围"), selection: $model.searchSource, [(nil, L("全部"))] + SearchSource.allCases.map { ($0, $0.label) })

                if hits.isEmpty {
                    EmptyHint(symbol: "magnifyingglass", title: L("没有找到“%@”", model.query), detail: L("换个说法，或把范围改成“全部”。")).frame(height: 300)
                }
                ForEach(groups, id: \.item.id) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        Button { model.open(group.item.id) } label: {
                            HStack {
                                Text(group.item.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ink)
                                Text(L("%d 处", group.hits.count)).font(.system(size: 12)).foregroundStyle(Theme.muted)
                            }
                        }
                        .buttonStyle(.plain)
                        VStack(spacing: 0) {
                            ForEach(group.hits.prefix(12)) { hit in
                                HitRow(hit: hit, query: model.query, still: still(hit)) { model.open(hit.itemID, at: hit.source == .title ? nil : hit.time) }
                                if hit.id != group.hits.prefix(12).last?.id { Rectangle().fill(Theme.softer).frame(height: 1).padding(.leading, 126).padding(.trailing, 14) }
                            }
                        }
                        .background(Theme.soft).clipShape(.rect(cornerRadius: Theme.panel))
                    }
                }
            }
            .padding(.horizontal, 30).padding(.top, 8).padding(.bottom, 30).frame(maxWidth: 960, alignment: .leading).frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: Key(query: model.query, source: model.searchSource)) {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let (db, query, source) = (library.db, model.query, model.searchSource)
            let found = await Task.detached { (try? db.search(query, source: source)) ?? [] }.value
            guard !Task.isCancelled else { return }
            for id in Set(found.map(\.itemID)) where frames[id] == nil { frames[id] = (try? db.frames(id)) ?? [] }
            hits = found
        }
        .onChange(of: model.openFirstHit) {
            if let first = groups.first?.hits.first { model.open(first.itemID, at: first.source == .title ? nil : first.time) }
        }
    }

    private var groups: [(item: MediaItem, hits: [SearchHit])] {
        let grouped = Dictionary(grouping: hits, by: \.itemID)
        return library.items.compactMap { item in grouped[item.id].map { (item, $0) } }
    }

    private func still(_ hit: SearchHit) -> URL? {
        guard let list = frames[hit.itemID], let frame = list.showing(at: hit.time) else { return nil }
        return library.frameURL(frame, of: hit.itemID)
    }
}

struct HitRow: View {
    let hit: SearchHit
    let query: String
    let still: URL?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Group { if let still { StillImage(url: still, pixels: 240) } else { ZStack { Theme.raised; Image(systemName: "waveform").foregroundStyle(Theme.muted) } } }
                    .frame(width: 100, height: 56).clipShape(.rect(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 5) {
                    Text(Self.highlighted(hit.text, query)).id(query).font(.system(size: 14)).foregroundStyle(Theme.ink).lineLimit(2).multilineTextAlignment(.leading)
                    HStack(spacing: 7) {
                        if hit.source != .title { Text(Timecode.string(hit.time)).font(.timecode).foregroundStyle(Theme.signal) }
                        Text(hit.source.label).font(.system(size: 11)).foregroundStyle(Theme.muted)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(12).background(hovering ? Theme.soft : .clear).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    /// The part of the text around the first match, with every match marked.
    /// Give the text (in a lazy list, the scroll view) `.id(query)`: SwiftUI does not draw it anew when only the marked part changes.
    static func highlighted(_ text: String, _ query: String, crops: Bool = true) -> AttributedString {
        var flat = text.replacingOccurrences(of: "\n", with: "  ").replacingOccurrences(of: "**", with: "")
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        if crops, let first = words.compactMap({ flat.range(of: $0, options: .caseInsensitive) }).min(by: { $0.lowerBound < $1.lowerBound }),
           flat.distance(from: flat.startIndex, to: first.lowerBound) > 40 {
            flat = "…" + flat[flat.index(first.lowerBound, offsetBy: -24)...]
        }
        var result = AttributedString(flat)
        for word in words {
            var from = result.startIndex
            while from < result.endIndex, let range = result[from...].range(of: word, options: .caseInsensitive) {
                result[range].inlinePresentationIntent = .stronglyEmphasized
                result[range].backgroundColor = Theme.signal.opacity(0.18)
                from = range.upperBound
            }
        }
        return result
    }
}
