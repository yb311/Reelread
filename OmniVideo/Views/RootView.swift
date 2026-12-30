import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(Library.self) private var library
    @Environment(AppSettings.self) private var settings
    @AppStorage("showsSidebar") private var showsSidebar = true
    @AppStorage("askWidth") private var askWidth = 360.0
    @State private var isDropTarget = false
    @State private var isFullScreen = false

    var body: some View {
        @Bindable var model = model
        @Bindable var library = library
        GeometryReader { proxy in
            ZStack {
                if let id = model.openID, library.item(id) != nil {
                    VideoView(id: id, model: model).id(id).environment(\.windowButtons, isFullScreen ? 0 : Theme.windowButtons)
                } else {
                    browser(proxy.size.width)
                }
            }
            // A new language redraws the content.
            .id(settings.language)
        }
        .background(Theme.canvas)
        .background(WindowChrome(isFullScreen: $isFullScreen))
        .ignoresSafeArea()
        .dropDestination(for: URL.self) { urls, _ in
            model.importFiles(urls)
            return true
        } isTargeted: { isDropTarget = $0 }
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.signal, lineWidth: 2)
                    .background(Theme.canvas.opacity(0.85), in: .rect(cornerRadius: 12))
                    .overlay { Text(L("松手即可导入")).font(.system(size: 22, weight: .semibold)).foregroundStyle(Theme.ink) }
                    .padding(10).ignoresSafeArea().allowsHitTesting(false)
            }
        }
        .sheet(item: $model.pendingImport) { ImportSheet(urls: $0.urls) }
        .sheet(isPresented: $model.showsSetup) { SetupGuide() }
        .sheet(item: $model.watch) { WatchSheet(request: $0) }
        .sheet(item: $model.export) { ExportSheet(ids: $0.ids) }
        .alert(L("从资料库移除？"), isPresented: Binding { model.pendingRemoval != nil } set: { if !$0 { model.pendingRemoval = nil } }) {
            Button(L("移除"), role: .destructive) { model.confirmRemoval() }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(L("会删除 %d 个视频的笔记、字幕和截图。原视频文件不受影响。", model.pendingRemoval?.count ?? 0))
        }
        .alert(L("没有录成"), isPresented: Binding { model.recorder.error != nil } set: { if !$0 { model.recorder.error = nil } }) {} message: { Text(model.recorder.error ?? "") }
        .alert(L("提示"), isPresented: Binding { model.notice != nil || library.notice != nil } set: { if !$0 { model.notice = nil; library.notice = nil } }) {} message: { Text(model.notice ?? library.notice ?? "") }
        .alert(L("出了点问题"), isPresented: Binding { library.problem != nil } set: { if !$0 { library.problem = nil } }) {} message: { Text(library.problem ?? "") }
    }

    private func browser(_ width: CGFloat) -> some View {
        @Bindable var model = model
        let asks = model.showsLibraryAssistant && !library.items.isEmpty
        // The questions and the library need the room more.
        let hasSidebar = showsSidebar && !(asks && width < 1100)
        let room = width - 16 - (hasSidebar ? Sidebar.width + 8 : 0)
        let ask = min(max(300, askWidth), max(300, min(560, room - 460)))
        return HStack(spacing: 0) {
            if hasSidebar { Sidebar().frame(width: Sidebar.width).padding(.trailing, 8) }
            LibraryView().environment(\.windowButtons, hasSidebar || isFullScreen ? 0 : Theme.windowButtons - 10).sheetSurface()
            if asks {
                SplitHandle(width: 8, size: -ask) { askWidth = min(560, max(300, -$0)) }
                VStack(spacing: 0) {
                    HStack {
                        Text(L("提问")).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ink)
                        WindowDragArea()
                        IconButton(symbol: "xmark", title: L("关闭"), size: 13) { model.showsLibraryAssistant = false }
                    }
                    .padding(.leading, 18).padding(.trailing, 12).frame(height: Theme.header)
                    AssistantView(assistant: model.libraryAssistant, items: model.askScope, onSeek: { id, time in if let id { model.open(id, at: time) } })
                }
                .frame(width: ask).sheetSurface()
            }
        }
        .padding(8)
    }
}

struct Sidebar: View {
    @Environment(AppModel.self) private var model
    @Environment(Library.self) private var library
    @State private var naming: Folder?
    @State private var name = ""

    static let width: CGFloat = 216

    var body: some View {
        VStack(spacing: 0) {
            WindowDragArea().frame(height: Theme.header - 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    row(L("全部"), "square.grid.2x2", library.items.count, .all)
                    let unfinished = library.items.filter { $0.status != .ready }.count
                    if unfinished > 0 { row(L("未完成"), "circle.dotted", unfinished, .unfinished) }
                    heading(L("类型"))
                    ForEach(ContentKind.allCases) { kind in
                        row(kind.title, kind.symbol, library.items.filter { $0.kind == kind && $0.status == .ready }.count, .kind(kind))
                    }
                    HStack(spacing: 0) {
                        heading(L("文件夹"))
                        Spacer()
                        IconButton(symbol: "plus", title: L("新建文件夹"), size: 11) { name = ""; naming = Folder(id: "", name: "") }.padding(.top, 10).padding(.trailing, 4)
                    }
                    ForEach(library.folders) { folder in
                        row(folder.name, "folder", library.items.filter { $0.folderID == folder.id }.count, .folder(folder.id)) { ids in
                            for id in ids { library.update(id) { $0.folderID = folder.id } }
                        }
                        .contextMenu {
                            Button(L("重命名…")) { name = folder.name; naming = folder }
                            Button(L("删除文件夹"), role: .destructive) {
                                library.deleteFolder(folder.id)
                                if model.filter == .folder(folder.id) { model.filter = .all }
                            }
                        }
                    }
                    if !library.tags.isEmpty {
                        heading(L("标签"))
                        ForEach(library.tags.prefix(12), id: \.name) { tag in row(tag.name, "number", tag.count, .tag(tag.name)) }
                    }
                }
                .padding(.bottom, 12)
            }
            .scrollBounceBehavior(.basedOnSize)
            VStack(spacing: 8) { RecordPanel(); DownloadPanel(); QueuePanel() }.padding(.vertical, 4)
        }
        .padding(.leading, 4)
        .alert(naming?.id == "" ? L("新建文件夹") : L("重命名文件夹"), isPresented: Binding { naming != nil } set: { if !$0 { naming = nil } }) {
            TextField(L("名称"), text: $name)
            Button(L("好")) {
                let trimmed = name.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty, let naming {
                    if naming.id.isEmpty { library.addFolder(trimmed) } else { library.renameFolder(naming.id, to: trimmed) }
                }
            }
            Button(L("取消"), role: .cancel) {}
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.muted).padding(.leading, 12).padding(.top, 16).padding(.bottom, 5)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ title: String, _ symbol: String, _ count: Int, _ filter: LibraryFilter, drop: (([String]) -> Void)? = nil) -> some View {
        SidebarRow(title: title, symbol: symbol, count: count, isOn: (model.filter ?? .all) == filter, drop: drop) { model.filter = filter; model.query = "" }
    }
}

private struct SidebarRow: View {
    let title: String
    let symbol: String
    let count: Int
    let isOn: Bool
    /// Takes videos that are dragged here.
    let drop: (([String]) -> Void)?
    let action: () -> Void
    @State private var hovering = false
    @State private var isTarget = false

    var body: some View {
        let button = Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 13, weight: .medium)).frame(width: 18)
                Text(title).font(.system(size: 13.5, weight: isOn ? .semibold : .regular)).lineLimit(1)
                Spacer(minLength: 4)
                Text("\(count)").font(.system(size: 12)).monospacedDigit().foregroundStyle(Theme.muted)
            }
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 12).frame(height: 34)
            .background(isOn || isTarget ? Theme.softer : hovering ? Theme.soft : .clear, in: .rect(cornerRadius: 7))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isOn ? .isSelected : [])
        if let drop {
            button.dropDestination(for: String.self) { ids, _ in drop(ids); return true } isTargeted: { isTarget = $0 }
        } else { button }
    }
}

/// Shows what is being worked on, with pause and stop.
struct QueuePanel: View {
    @Environment(Processor.self) private var processor
    @Environment(Library.self) private var library

    var body: some View {
        let waiting = processor.queued.count
        if processor.activity != nil || waiting > 0 {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 2) {
                    Text(processor.isPaused ? L("已暂停") : processor.activity?.stage ?? L("等待中")).font(.label).foregroundStyle(Theme.ink)
                    Spacer()
                    IconButton(symbol: processor.isPaused ? "play.fill" : "pause.fill", title: processor.isPaused ? L("继续队列") : L("暂停队列"), size: 11) {
                        processor.setPaused(!processor.isPaused)
                    }
                    IconButton(symbol: "xmark", title: L("全部停止"), size: 11) { processor.stopAll() }
                }
                if let activity = processor.activity {
                    ProgressLine(fraction: activity.fraction)
                    Text(library.item(activity.itemID)?.title ?? "").font(.system(size: 11)).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.middle)
                }
                if waiting > 0 { Text(L("还有 %d 个在排队", waiting)).font(.system(size: 11)).foregroundStyle(Theme.muted) }
            }
            .padding(.leading, 14).padding(.trailing, 10).padding(.top, 9).padding(.bottom, 13)
            .background(Theme.soft, in: .rect(cornerRadius: Theme.panel))
        }
    }
}

struct ProgressLine: View {
    let fraction: Double
    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.softer)
                Capsule().fill(Theme.ink).frame(width: max(3, proxy.size.width * fraction))
            }
        }
        .frame(height: 4)
        .animation(.easeOut(duration: 0.3), value: fraction)
        .accessibilityElement().accessibilityLabel(L("进度")).accessibilityValue("\(Int(fraction * 100))%")
    }
}
