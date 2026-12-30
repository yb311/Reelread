import SwiftUI

struct NotesPane: View {
    let item: MediaItem
    let document: VideoDocument
    /// Lives as long as the video is open, so that changing tabs keeps the place and the way back.
    let editor: NoteEditor
    let activeSection: String?
    let follows: Bool
    /// Changes when the current part should be shown even if nothing is playing.
    let jump: Int
    let seek: (Double) -> Void
    let capture: ((String) -> Void)?
    @Environment(AppModel.self) private var model
    @Environment(Library.self) private var library
    @Environment(Processor.self) private var processor
    @Environment(AppSettings.self) private var settings
    @State private var zoomed: Frame?

    private struct Around: Equatable { var header: NoteEditor.Header, states: [NoteEditor.State] }

    var body: some View {
        if document.note != nil {
            VStack(spacing: 0) {
                if item.status != .ready { StatusBanner(item: item).padding(.horizontal, 18).padding(.bottom, 8) }
                EditorView(view: editor.webView)
            }
            .onAppear {
                editor.actions = actions
                editor.setActive(activeSection, scrolls: false)
            }
            .onChange(of: around, initial: true) { _, around in
                editor.show(header: around.header, isNumbered: item.kind == .tutorial, highlights: item.kind == .conversation ? L("结论") : L("要点"), states: around.states)
            }
            .onChange(of: capture == nil) { editor.actions = actions }
            .onChange(of: item.status) { editor.actions = actions }
            .onChange(of: jump) { editor.setActive(activeSection, scrolls: true) }
            .onChange(of: activeSection) { _, id in editor.setActive(id, scrolls: follows) }
            .overlay { if let zoomed { Zoomed(url: library.frameURL(zoomed, of: item.id), marks: document.marks(of: zoomed)) { self.zoomed = nil } } }
        } else {
            PendingView(item: item, title: item.mode == .transcriptOnly ? L("没有生成笔记") : L("还没有笔记"), action: L("生成笔记")) { processor.redo(.notes, item.id) }
        }
    }

    private var around: Around {
        let drawing = document.drawing.sorted().map { NoteEditor.State(section: $0, kind: .drawing) }
        let errors = document.drawingErrors.sorted { $0.key < $1.key }.map { NoteEditor.State(section: $0.key, kind: .error, text: $0.value) }
        return Around(header: .init(title: item.title, kind: item.kind.title, length: Timecode.spoken(item.duration), tags: item.tags),
                      states: drawing + errors + editor.writing.values.sorted { $0.section < $1.section })
    }

    private var actions: NoteEditor.Actions {
        let zoom = { (frame: Frame) in
            // Keys are for the picture now: Escape closes it, and nothing is written behind it.
            NSApp.keyWindow?.makeFirstResponder(nil)
            zoomed = frame
        }
        var actions = NoteEditor.Actions(seek: seek, zoom: zoom, capture: capture)
        if item.hasVideo, item.hasMedia, item.status == .ready { actions.watch = { [model, item] in model.watch = .init(item: item.id, section: $0) } }
        actions.draw = { [document, processor, settings] in document.draw($0, for: $1, at: $2, ai: processor.ai(.notes), settings: settings) }
        actions.rewrite = { [weak editor, processor, settings] in editor?.rewrite($0, $1, ai: processor.ai(.notes), language: settings.noteLanguageName) }
        actions.annotate = { [weak editor, processor, settings] in editor?.annotate($0, in: $1, ai: processor.ai(.notes), language: settings.noteLanguageName) }
        actions.addTag = { [library, item] tag in library.update(item.id) { if !$0.tags.contains(tag) { $0.tags.append(tag) } } }
        actions.removeTag = { [library, item] tag in library.update(item.id) { $0.tags.removeAll { $0 == tag } } }
        return actions
    }
}

/// Shows the page of the editor, which outlives this view.
private struct EditorView: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ container: NSView, context: Context) {
        guard view.superview !== container else { return }
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
    }
}

struct Zoomed: View {
    let url: URL
    var marks: [StillMark] = []
    let close: () -> Void
    var body: some View {
        ZStack {
            Rectangle().fill(.black.opacity(0.82))
            VStack(spacing: 12) {
                if let image = MediaTools.thumbnail(url, maxPixels: 4000) { Image(decorative: MarkedStill.draw(marks, on: image), scale: 1).resizable().scaledToFit() }
                if marks.contains(where: { !$0.text.isEmpty }) { FlowLayout(spacing: 16) { MarkLegend(marks: marks, size: 14, ink: .white) } }
            }
            .padding(18)
        }
        .onTapGesture(perform: close)
        .background { Button("", action: close).keyboardShortcut(.cancelAction).opacity(0) }
        .accessibilityLabel(L("放大的画面，点击关闭"))
    }
}

// MARK: - Unfinished states

/// Says what is happening to a video whose results are not all there yet.
struct StatusBanner: View {
    let item: MediaItem
    @Environment(Processor.self) private var processor
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        if item.status != .ready {
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(message).font(.system(size: 13)).foregroundStyle(item.status == .failed ? Theme.bad : Theme.ink).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    switch item.status {
                    case .needsKey: Button(L("打开设置")) { openSettings() }.buttonStyle(.smallSoft)
                    case .failed, .stopped: Button(L("重试")) { processor.enqueue([item.id]) }.buttonStyle(.smallSoft)
                    default: Button(L("停止")) { processor.stop([item.id]) }.buttonStyle(.smallSoft)
                    }
                }
                if let activity = processor.activity, activity.itemID == item.id { ProgressLine(fraction: activity.fraction) }
            }
            .padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 11).background(Theme.soft, in: .rect(cornerRadius: Theme.panel))
        }
    }

    private var message: String {
        if let activity = processor.activity, activity.itemID == item.id { return activity.stage }
        return switch item.status {
        case .needsKey: item.hasVideo ? L("截图已经好了。在设置里选好 AI 后会继续生成字幕和笔记。") : L("在设置里选好 AI 后会生成字幕和笔记。")
        case .failed: item.error ?? L("处理失败")
        case .stopped: L("已停止。重试会从上次完成的地方继续。")
        default: processor.isPaused ? L("队列已暂停") : L("排队中")
        }
    }
}

struct PendingView: View {
    let item: MediaItem
    let title: String
    let action: String
    let start: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            if item.status == .ready {
                Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.ink)
                if item.hasMedia { Button(action, action: start).buttonStyle(.main) }
            } else {
                StatusBanner(item: item).frame(maxWidth: 420)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(26)
    }
}
