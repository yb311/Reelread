import SwiftUI

struct TranscriptPane: View {
    let item: MediaItem
    let document: VideoDocument
    let activeLine: String?
    let follows: Bool
    let jump: Int
    let seek: (Double) -> Void
    let ask: ([TranscriptLine]) -> Void
    @Environment(Processor.self) private var processor
    @Environment(AppSettings.self) private var settings
    @State private var query = ""
    @State private var editing: String?
    @State private var draft = ""
    private enum Field { case text, translation }
    @FocusState private var field: Field?
    @State private var translationDraft = ""
    @State private var collapsed: Set<String> = []
    @State private var naming: Naming?
    @State private var name = ""

    enum Naming: Equatable { case everywhere(String), selected }

    struct Block: Identifiable {
        var speaker: String
        var lines: [TranscriptLine]
        var id: String { lines[0].id }
    }

    static func blocks(_ lines: [TranscriptLine]) -> [Block] {
        var blocks: [Block] = []
        for line in lines {
            if blocks.last?.speaker == line.speaker { blocks[blocks.count - 1].lines.append(line) } else { blocks.append(Block(speaker: line.speaker, lines: [line])) }
        }
        return blocks
    }

    var body: some View {
        if document.lines.isEmpty {
            PendingView(item: item, title: item.mode == .notesOnly ? L("没有生成字幕") : L("没有听到说话声"), action: L("生成字幕")) { processor.redo(.transcript, item.id) }
        } else {
            VStack(spacing: 0) {
                searchField
                if item.status != .ready { StatusBanner(item: item).padding(.horizontal, 18).padding(.bottom, 10) }
                list
            }
            .overlay(alignment: .bottom) { if !document.selection.isEmpty { actionBar } }
            .alert(naming == .selected ? L("所选字幕的说话人") : L("重命名说话人"), isPresented: Binding { naming != nil } set: { if !$0 { naming = nil } }) {
                TextField(L("名字"), text: $name)
                Button(L("好")) {
                    switch naming {
                    case .everywhere(let old): document.renameSpeaker(old, to: name)
                    case .selected: document.setSpeaker(name, for: document.selection)
                    case nil: break
                    }
                }
                Button(L("取消"), role: .cancel) {}
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted).font(.system(size: 12))
                TextField(L("在字幕里查找"), text: $query).textFieldStyle(.plain).font(.system(size: 13))
                if !query.isEmpty {
                    Text("\(shown.count)").font(.timecode).foregroundStyle(Theme.muted)
                    IconButton(symbol: "xmark", title: L("清除"), size: 10) { query = "" }
                }
            }
            .padding(.leading, 12).padding(.trailing, 5).frame(height: 34).background(Theme.soft, in: .rect(cornerRadius: Theme.radius))
            translationMenu
        }
        .padding(.horizontal, 18).padding(.top, 2).padding(.bottom, 10)
    }

    /// Which language is shown here and on the picture, and making the translation.
    private var translationMenu: some View {
        @Bindable var settings = settings
        let target = AppSettings.name(settings.subtitleLanguageCode)
        return Menu {
            if document.isTranslated {
                Picker(L("显示"), selection: $settings.captionContent) { ForEach(Subtitles.Content.allCases) { Text($0.title).tag($0) } }.pickerStyle(.inline)
                Divider()
            }
            Button(document.isTranslated ? L("重新翻译成%@", target) : L("翻译成%@", target)) { settings.captionContent = .both; processor.redo(.translation, item.id) }
                .disabled(!item.hasMedia || item.status == .working || item.status == .queued)
            Picker(L("翻译语言"), selection: $settings.subtitleLanguage) {
                Text(L("与笔记相同")).tag("auto")
                ForEach(AppSettings.noteLanguages, id: \.self) { Text(AppSettings.name($0)).tag($0) }
            }
            .pickerStyle(.menu)
        } label: {
            Label(document.isTranslated ? settings.captionContent.title : L("翻译"), systemImage: "character.bubble")
        }
        .flatMenu().id("\(document.isTranslated)\(settings.captionContent.rawValue)").help(L("字幕翻译"))
    }

    private func beginEditing(_ line: TranscriptLine) { 
        if let current = document.lines.first(where: { $0.id == editing }) { finishEditing(current) }
        document.selection = []
        (draft, translationDraft, editing) = (line.text, line.translation, line.id)
    }

    private func finishEditing(_ line: TranscriptLine) {
        document.setText(draft, of: line.id)
        if !line.translation.isEmpty { document.setTranslation(translationDraft, of: line.id) }
        editing = nil
    }

    private var shown: [TranscriptLine] {
        let text = query.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? document.lines : document.lines.filter { $0.text.localizedCaseInsensitiveContains(text) || $0.translation.localizedCaseInsensitiveContains(text) || $0.speaker.localizedCaseInsensitiveContains(text) }
    }

    private var list: some View {
        let speakers = document.speakers
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Self.blocks(shown)) { block in
                        speakerHeader(block, speakers)
                        if !collapsed.contains(block.id) { ForEach(block.lines) { row($0).id($0.id) } }
                    }
                }
                .padding(.horizontal, 18).padding(.bottom, 100)
            }
            .onChange(of: jump) { if let activeLine { withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(activeLine, anchor: .center) } } }
            .onChange(of: activeLine) { _, id in
                if follows, editing == nil, let id { withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(id, anchor: .center) } }
            }
            .onAppear { if let activeLine { proxy.scrollTo(activeLine, anchor: .center) } }
            // Lazy rows that stay keep the marks of an earlier search, so every search has a list of its own.
            .id(query)
        }
    }

    private func speakerHeader(_ block: Block, _ speakers: [String]) -> some View {
        let color = Theme.speakers[(speakers.firstIndex(of: block.speaker) ?? 0) % Theme.speakers.count]
        return HStack(spacing: 7) {
            Button {
                if collapsed.remove(block.id) == nil { collapsed.insert(block.id) }
            } label: {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).rotationEffect(.degrees(collapsed.contains(block.id) ? 0 : 90)).foregroundStyle(Theme.muted).frame(width: 14, height: 18)
            }
            .buttonStyle(.plain).accessibilityLabel(L("折叠"))
            Button { name = block.speaker; naming = .everywhere(block.speaker) } label: {
                Text(block.speaker).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(color)
            }
            .buttonStyle(.plain).help(L("点击改名，全部字幕一起改"))
            if collapsed.contains(block.id) { Text(L("%d 句", block.lines.count)).font(.system(size: 11)).foregroundStyle(Theme.muted) }
        }
        .padding(.top, 15).padding(.bottom, 4)
    }

    private func row(_ line: TranscriptLine) -> some View {
        let isActive = line.id == activeLine, isSelected = document.selection.contains(line.id)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            TimeButton(time: line.start) { seek(line.start) }.frame(width: 64, alignment: .leading)
            if editing == line.id {
                VStack(spacing: 5) {
                    TextField(L("原文"), text: $draft, axis: .vertical).focused($field, equals: .text)
                    if !line.translation.isEmpty { TextField(L("译文"), text: $translationDraft, axis: .vertical).focused($field, equals: .translation) }
                }
                .textFieldStyle(.roundedBorder).font(.system(size: 14))
                .onSubmit { finishEditing(line) }.onExitCommand { editing = nil }
                .onAppear {
                    field = .text
                    // All of it would be selected, and the first key would replace the sentence.
                    DispatchQueue.main.async { NSApp.sendAction(#selector(NSResponder.moveToEndOfDocument(_:)), to: nil, from: nil) }
                }
                // What was written counts, also when one simply goes on elsewhere.
                .onChange(of: field) { _, field in if field == nil, editing == line.id { finishEditing(line) } }
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    if settings.captionContent != .translated || line.translation.isEmpty {
                        Text(HitRow.highlighted(line.text, query, crops: false)).font(.system(size: 15, weight: isActive ? .medium : .regular)).foregroundStyle(Theme.ink)
                    }
                    if settings.captionContent != .original, !line.translation.isEmpty {
                        Text(HitRow.highlighted(line.translation, query, crops: false)).font(.system(size: settings.captionContent == .both ? 13.5 : 15))
                            .foregroundStyle(settings.captionContent == .both ? Theme.muted : Theme.ink)
                    }
                }
                .lineSpacing(4).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 7).padding(.horizontal, 8)
        .background(isSelected ? Theme.softer : isActive ? Theme.soft : .clear, in: .rect(cornerRadius: Theme.radius))
        .overlay { if isSelected { RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.ink, lineWidth: 1.5) } }
        .contentShape(.rect)
        // One gesture for all: with a second one for double clicks this would come late, when the keys held are no longer known.
        .onTapGesture {
            let event = NSApp.currentEvent, flags = event?.modifierFlags ?? []
            if event?.clickCount == 2, flags.isDisjoint(with: [.shift, .command]) { beginEditing(line) }
            else if flags.contains(.shift) || flags.contains(.command) || !document.selection.isEmpty { document.select(line.id, extending: flags.contains(.shift)) }
            else { seek(line.start) }
        }
        .contextMenu {
            Button(L("编辑")) { beginEditing(line) }
            Button(isSelected ? L("取消选择") : L("选择")) { document.select(line.id, extending: false) }
            Button(L("复制")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(settings.captionContent.text(line), forType: .string) }
            Button(L("就这句提问")) { ask([line]) }
            Divider()
            Button(L("删除"), role: .destructive) { document.delete([line.id]) }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var actionBar: some View {
        let selected = document.lines.filter { document.selection.contains($0.id) }
        return HStack(spacing: 2) {
            Text(L("已选 %d 句", selected.count)).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1).fixedSize().padding(.trailing, 10)
            ViewThatFits(in: .horizontal) {
                actions(selected)
                actions(selected).environment(\.hidesTitles, true)
            }
            IconButton(symbol: "xmark", title: L("取消选择"), size: 13, kind: .soft) { document.selection = [] }.padding(.leading, 6)
        }
        .padding(.leading, 20).padding(.trailing, 8).frame(height: 50)
        .floating().padding(.horizontal, 12).padding(.bottom, 20)
    }

    private func actions(_ selected: [TranscriptLine]) -> some View {
        HStack(spacing: 2) {
            Menu {
                ForEach(document.speakers, id: \.self) { speaker in Button(speaker) { document.setSpeaker(speaker, for: document.selection) } }
                Divider()
                Button(L("新的说话人…")) { name = ""; naming = .selected }
            } label: { Label(L("说话人"), systemImage: "person") }.flatMenu().help(L("说话人"))
            Button { document.merge(document.selection) } label: { Label(L("合并"), systemImage: "arrow.triangle.merge") }.help(L("合并")).disabled(selected.count < 2)
            Button { ask(selected); document.selection = [] } label: { Label(L("提问"), systemImage: "bubble.left") }.help(L("提问"))
            Button { document.delete(document.selection) } label: { Label(L("删除"), systemImage: "trash") }.help(L("删除"))
        }
        .buttonStyle(.quiet).fixedSize()
    }
}

/// Every key moment, and all text that appears in the picture.
struct StillsPane: View {
    let item: MediaItem
    let document: VideoDocument
    let seek: (Double) -> Void
    @Environment(Library.self) private var library
    @Environment(Processor.self) private var processor
    @State private var showsText = false
    @State private var copied = false

    var body: some View {
        if document.frames.isEmpty {
            PendingView(item: item, title: L("没有截图"), action: L("全部重做")) { processor.redo(.everything, item.id) }
        } else {
            VStack(spacing: 0) {
                HStack {
                    Segments(L("内容"), selection: $showsText, [(false, L("关键画面 %d", document.frames.count)), (true, L("画面文字 %d", document.screen.count))])
                    Spacer()
                    if showsText, !document.screen.isEmpty {
                        Button(copied ? L("已复制") : L("复制全部")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(document.screen.map { "[\(Timecode.string($0.start))] \($0.text)" }.joined(separator: "\n"), forType: .string)
                            copied = true
                        }
                        .buttonStyle(.quiet)
                    }
                }
                .padding(.horizontal, 18).padding(.top, 2).padding(.bottom, 14)
                if item.status != .ready { StatusBanner(item: item).padding(.horizontal, 18).padding(.bottom, 10) }
                if showsText { text } else { stills }
            }
        }
    }

    private var stills: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 18, alignment: .top)], alignment: .leading, spacing: 20) {
                ForEach(document.frames) { frame in
                    Button { seek(frame.time) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Color.clear.aspectRatio(16 / 9, contentMode: .fit).overlay { StillImage(url: library.frameURL(frame, of: item.id)) }
                                .clipShape(.rect(cornerRadius: Theme.radius))
                            Text(Timecode.string(frame.time)).font(.timecode).foregroundStyle(Theme.signal)
                                .padding(.horizontal, 7).frame(height: 21).background(Theme.signal.opacity(0.1), in: .rect(cornerRadius: 5))
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain).help(L("跳到这里"))
                }
            }
            .padding(.horizontal, 18).padding(.bottom, 100)
        }
    }

    /// Lines that appear together form one entry.
    private var groups: [(time: Double, text: String)] {
        var groups: [(time: Double, lines: [ScreenLine])] = []
        for line in document.screen {
            if let last = groups.last, line.start - last.time < 0.3 { groups[groups.count - 1].lines.append(line) } else { groups.append((line.start, [line])) }
        }
        return groups.map { group in
            var seen = Set<String>()
            return (group.time, group.lines.sorted { $0.place < $1.place }.map(\.text).filter { seen.insert($0).inserted }.joined(separator: "\n"))
        }
    }

    private var text: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        TimeButton(time: group.time) { seek(group.time) }.frame(width: 64, alignment: .leading)
                        Text(group.text).font(.system(size: 15)).lineSpacing(4).foregroundStyle(Theme.ink).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 9)
                    Rectangle().fill(Theme.line).frame(height: 1)
                }
                if document.screen.isEmpty, item.status == .ready { Text(L("画面上没有文字")).font(.system(size: 13)).foregroundStyle(Theme.muted) }
            }
            .padding(.horizontal, 18).padding(.bottom, 100)
        }
    }
}
