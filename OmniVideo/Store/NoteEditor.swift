import AppKit
import Observation
import WebKit

/// The notes of an open video as one document that is written in where it stands. The page is in
/// Editor/; it is loaded from the app and has no access to the network.
@MainActor @Observable
final class NoteEditor: NSObject {
    /// What the page asks for that is not about the text.
    struct Actions {
        var seek: (Double) -> Void = { _ in }
        var zoom: (Frame) -> Void = { _ in }
        /// Points things out in a still. Nil where the AI cannot see.
        var annotate: ((Frame, String) -> Void)?
        var capture: ((String) -> Void)?
        var watch: ((String) -> Void)?
        var draw: (Diagram.Kind?, String?, Int?) -> Void = { _, _, _ in }
        var rewrite: (Prompts.Rewrite, String?) -> Void = { _, _ in }
        var addTag: (String) -> Void = { _ in }
        var removeTag: (String) -> Void = { _ in }
    }

    /// What the AI is doing in a part of the notes, shown there.
    struct State: Encodable, Equatable {
        enum Kind: String, Encodable { case drawing, writing, error, suggestion }
        /// "" for the diagrams of the video, "overview", or a section.
        var section: String
        var kind: Kind
        var text = ""
        var nodes: [Tree] = []
    }

    struct Header: Encodable, Equatable { var title: String, kind: String, length: String, tags: [String] }

    private(set) var canUndo = false
    /// Something in the page has the keyboard.
    private(set) var isWriting = false
    /// Rewritten texts and what became of them, by section.
    private(set) var writing: [String: State] = [:]
    @ObservationIgnored var actions = Actions() { didSet { if actions.capture == nil || actions.watch == nil || oldValue.capture == nil || oldValue.watch == nil || (actions.annotate == nil) != (oldValue.annotate == nil) { sendAbilities() } } }
    @ObservationIgnored let webView: WKWebView
    @ObservationIgnored private let document: VideoDocument
    @ObservationIgnored private let library: Library
    /// The page is loaded and waits for its text.
    @ObservationIgnored private var isLoaded = false
    /// The page has the notes.
    @ObservationIgnored private(set) var isReady = false
    @ObservationIgnored private var active: String?
    @ObservationIgnored private var header: Header?
    @ObservationIgnored private var isNumbered = false
    @ObservationIgnored private var highlights = ""
    @ObservationIgnored private var states: [State] = []
    /// Changes to notes that have been replaced since are not taken.
    @ObservationIgnored private var generation = 0

    init(document: VideoDocument, library: Library) {
        (self.document, self.library) = (document, library)
        let configuration = WKWebViewConfiguration(), handlers = Handlers()
        configuration.setURLSchemeHandler(handlers, forURLScheme: "omni")
        configuration.userContentController.add(handlers, name: "omni")
        configuration.websiteDataStore = .nonPersistent()
        webView = PageView(frame: CGRect(x: 0, y: 0, width: 600, height: 600), configuration: configuration)
        super.init()
        handlers.editor = self
        webView.navigationDelegate = handlers
        webView.underPageBackgroundColor = .clear
        webView.setValue(false, forKey: "drawsBackground")
        #if DEBUG
        webView.isInspectable = true
        #endif
        webView.load(URLRequest(url: URL(string: "omni://app/editor.html")!))
        document.editor = self
    }

    private var tree: NoteTree { NoteTree(itemID: document.id, frames: document.frames) { [document] in document.screenText(at: $0) } }

    // MARK: To the page

    private func call(_ function: String, _ arguments: any Encodable...) {
        guard isReady else { return }
        let list = arguments.map { String(decoding: (try? JSONEncoder().encode($0)) ?? Data("null".utf8), as: UTF8.self) }
        webView.evaluateJavaScript("omni.\(function)(\(list.joined(separator: ",")));0")
    }

    /// Everything around the text. Only what is new is sent.
    func show(header: Header, isNumbered: Bool, highlights: String, states: [State]) {
        let old = (self.header, self.states, self.isNumbered, self.highlights)
        (self.header, self.isNumbered, self.highlights, self.states) = (header, isNumbered, highlights, states)
        if old.0 != header { call("setHeader", header) }
        if old.2 != isNumbered || old.3 != highlights { call("setLook", isNumbered, highlights) }
        if old.1 != states { call("states", states) }
    }

    func setActive(_ section: String?, scrolls: Bool) {
        active = section
        call("setActive", section, scrolls)
    }

    /// The notes were made again.
    func reload() {
        generation += 1
        guard isReady, let note = document.note else { return start() }
        call("setDoc", tree.tree(note), generation)
    }

    /// Where something was asked for, or else at the end.
    func insert(_ node: Tree, in section: String?, isCapture: Bool = false) { call("insert", node, section, isCapture) }

    func undo() { call("undo") }

    // MARK: Pointing things out in a still

    private struct Marking: Encodable, Equatable { var busy = false, error: String? }
    /// By the name of the still.
    @ObservationIgnored private var marking: [String: Marking] = [:] { didSet { if marking != oldValue { call("marking", marking) } } }

    func annotate(_ frame: Frame, in section: String, ai: AI?, language: String) {
        let ref = Placed.ref(frame.id)
        guard marking[ref]?.busy != true else { return }
        guard let ai else { marking[ref] = Marking(error: L("先在设置里选好写笔记的 AI。")); return }
        guard ai.limits.seesPictures else { marking[ref] = Marking(error: L("现在写笔记用的 AI 看不了图片，在设置里换一个能看图的。")); return }
        marking[ref] = Marking(busy: true)
        let url = library.frameURL(frame, of: document.id), part = document.note?.sections.first { $0.id == section }, lines = document.lines, screen = document.screen
        Task {
            do {
                let marks = try await Meter.$current.withValue(document.meter) { try await Annotator.marks(in: frame, at: url, of: part, lines: lines, screen: screen, ai: ai, language: language) }
                marking[ref] = marks.isEmpty ? Marking(error: L("AI 觉得这张图里没有需要特别标出来的。")) : nil
                if !marks.isEmpty { call("annotate", ref, marks.map(NoteTree.mark)) }
            } catch { marking[ref] = Marking(error: error.localizedDescription) }
        }
    }

    /// The still as it is shown, with its marks.
    private func picture(_ frame: Frame) -> NSImage? {
        guard let image = MediaTools.thumbnail(library.frameURL(frame, of: document.id), maxPixels: 4000) else { return nil }
        return NSImage(cgImage: MarkedStill.draw(document.marks(of: frame), on: image), size: .zero)
    }

    /// Takes over what was written in the last moment. The editor has to live until then.
    func finish() { webView.evaluateJavaScript("omni.flush();0") { _, _ in withExtendedLifetime(self) {} } }

    private struct Abilities: Encodable { var capture: Bool, watch: Bool, annotate: Bool }
    private var abilities: Abilities { Abilities(capture: actions.capture != nil, watch: actions.watch != nil, annotate: actions.annotate != nil) }
    private func sendAbilities() { call("setCan", abilities) }

    private struct Start: Encodable { var strings: [String: String], numbered: Bool, header: Header?, doc: Tree, can: Abilities, generation: Int }

    /// The page and the notes come in any order; the later one starts it.
    private func start() {
        guard isLoaded, !isReady, let note = document.note else { return }
        isReady = true
        document.handOver()
        var strings = Self.strings
        strings["highlights"] = highlights
        call("start", Start(strings: strings, numbered: isNumbered, header: header, doc: tree.tree(note), can: abilities, generation: generation))
        call("states", states)
        if !marking.isEmpty { call("marking", marking) }
        call("setActive", active, false)
    }

    // MARK: From the page

    fileprivate func receive(_ message: [String: Any]) {
        let section = message["section"] as? String, id = message["id"] as? String ?? "", text = message["text"] as? String ?? ""
        switch message["type"] as? String {
        case "ready":
            // Also after the system ended the page.
            (isLoaded, isReady) = (true, false)
            start()
        case "change":
            guard message["generation"] as? Int == generation, let note = document.note, let json = message["doc"] as? String,
                  let new = try? JSONDecoder().decode(Tree.self, from: Data(json.utf8)) else { return }
            document.set(tree.note(new, before: note))
        case "undo": if case let can = message["can"] as? Bool ?? false, can != canUndo { canUndo = can }
        case "focus": isWriting = message["on"] as? Bool ?? false
        case "seek": (message["time"] as? Double).map(actions.seek)
        case "zoom": document.frame("\(document.id)/\(id)").map(actions.zoom)
        case "annotate": if let section, let frame = document.frame("\(document.id)/\(id)") { actions.annotate?(frame, section) }
        case "dismissMarks": marking[id] = nil
        case "capture": section.map { actions.capture?($0) }
        case "watch": section.map { actions.watch?($0) }
        case "draw":
            let kind = (message["kind"] as? String).flatMap(Diagram.Kind.init), blocks = MarkdownText.located(document.note?.sections.first { $0.id == section }?.body ?? "")
            let index = message["index"] as? Int
            actions.draw(kind, section, section == nil ? nil : index.flatMap { blocks.indices.contains($0) ? blocks[$0].line : nil })
        case "rewrite": actions.rewrite(message["mode"] as? String == "expand" ? .expand : .improve, section)
        case "dismiss":
            let key = section ?? ""
            writing[key] = nil
            document.dismissDrawingError(key == "" ? nil : key)
        case "addTag": actions.addTag(message["tag"] as? String ?? "")
        case "removeTag": actions.removeTag(message["tag"] as? String ?? "")
        case "copyText": copy { $0.setString(text, forType: .string) }
        case "copyStill":
            if let frame = document.frame("\(document.id)/\(id)"), let image = picture(frame) { copy { $0.writeObjects([image]) } }
        case "copyDiagram":
            let all = (document.note?.diagrams ?? []) + (document.note?.sections.flatMap { $0.diagrams ?? [] } ?? [])
            if let diagram = all.first(where: { $0.id == id }), let image = DiagramDrawing.picture(diagram) { copy { $0.writeObjects([image]) } }
        case "link": (message["url"] as? String).flatMap { URL(string: $0) }.map(open)
        case "menu":
            let at = message["at"] as? [String: Double], place = at.flatMap { at in at["x"].flatMap { x in at["y"].map { NSPoint(x: x, y: $0) } } }
            MenuEntry.popUp(entries(message["entries"] as? [[String: Any]] ?? []), at: place, in: webView)
        default: break
        }
    }

    private func copy(_ write: (NSPasteboard) -> Void) {
        NSPasteboard.general.clearContents()
        write(.general)
    }

    private func open(_ url: URL) { if ["http", "https", "mailto"].contains(url.scheme?.lowercased()) { NSWorkspace.shared.open(url) } }

    private func entries(_ list: [[String: Any]]) -> [MenuEntry] {
        list.map { entry in
            MenuEntry(title: entry["title"] as? String ?? "", symbol: entry["symbol"] as? String, isOn: entry["on"] as? Bool ?? false, isDisabled: entry["off"] as? Bool ?? false,
                      children: entries(entry["children"] as? [[String: Any]] ?? [])) { [weak self] in
                guard let self else { return }
                webView.window?.makeFirstResponder(webView)
                call("chose", entry["id"] as? Int)
            }
        }
    }

    // MARK: Rewriting

    /// What the AI writes is only a suggestion until it is accepted.
    func rewrite(_ mode: Prompts.Rewrite, _ id: String?, ai: AI?, language: String) {
        guard let note = document.note else { return }
        let key = id ?? "overview", section = note.sections.first { $0.id == id }
        guard writing[key]?.kind != .writing else { return }
        func fail(_ text: String) { writing[key] = State(section: key, kind: .error, text: text) }
        guard let ai else { return fail(L("先在设置里选好写笔记的 AI。")) }
        let text = section?.body ?? note.overview
        if text.isEmpty { return }
        let end = section.flatMap { section in note.sections.first { $0.start > section.start }?.start } ?? .infinity
        let context = document.material(section?.start ?? 0, end, limit: min(section == nil ? 160_000 : 60_000, ai.limits.material))
        let prompt = ai.reminding(Prompts.rewrite(mode, text: text, transcript: context, language: language), language)
        writing[key] = State(section: key, kind: .writing)
        Task {
            do {
                let result = try await Meter.$current.withValue(document.meter) { try await ai.client.generate(model: ai.model, system: nil, messages: [ChatMessage(fromUser: true, text: prompt)]) }
                let current = document.note?.sections.first { $0.id == id }
                writing[key] = State(section: key, kind: .suggestion, text: result, nodes: tree.blocks(result, of: current))
            } catch { fail(error.localizedDescription) }
        }
    }

    // MARK: Words of the page

    static var strings: [String: String] {
        var strings = [
            "jump": L("跳到这里"), "more": L("更多"), "text": L("文字"), "heading": L("小标题"), "bullet": L("列表"), "number": L("编号列表"), "quote": L("引用"), "box": L("提示框"),
            "table": L("表格"), "drawAI": L("让 AI 画图表"), "drawKind": L("指定图表类型"), "drawSelf": L("自己画图表"), "turnInto": L("改成"), "alone": L("单独占一行"), "together": L("和这张图并排"), "beside": L("放在文字旁边"),
            "caption": L("修改说明"), "copyPicture": L("复制图片"), "copyWords": L("复制画面上的文字"), "copyLatex": L("复制 LaTeX"), "copy": L("复制"), "up": L("上移"), "down": L("下移"),
            "below": L("在下面加一条"), "above": L("在上方插入"), "belowRow": L("在下面插入"), "markAI": L("让 AI 标注"), "markSelf": L("自己标注"), "markBox": L("加一个框"), "markArrow": L("加一个箭头"), "markNone": L("清除标注"), "markWords": L("写上这是什么"), "marking": L("正在标注…"),
            "marker": L("划重点"), "unmark": L("取消划重点"), "comment": L("写批注"), "commentEdit": L("修改批注"), "commentHint": L("写下你的批注"), "remove": L("删除"), "row": L("行"), "columnMenu": L("列"), "removeRow": L("删除这一行"), "removeColumn": L("删除这一列"),
            "left": L("在左侧插入"), "right": L("在右侧插入"), "addRow": L("加一行"), "addColumn": L("加一列"), "capture": L("加入当前画面"), "watch": L("深度看这一段…"),
            "improve": L("让 AI 改写"), "expand": L("让 AI 扩写"), "insertEnd": L("在末尾插入"), "removeSection": L("删除这一段"), "formula": L("公式"), "code": L("代码"), "sameLevel": L("加一项"),
            "nextLevel": L("加下一级"), "done": L("完成"), "enlarge": L("放大"), "needsNumber": L("柱状图的数值要写成数字，比如 1,200、18% 或 3.5万。"), "title": L("标题"), "time": L("时间"),
            "name": L("名称"), "arrow": L("箭头上的字"), "value": L("数值"), "detail": L("说明"), "write": L("写点什么"), "slash": L("写点什么，或输入 / 插入表格和图表"), "insertBelow": L("在下面插入"), "gripHint": L("拖动可以移动，点击有更多操作"),
            "address": L("网址"), "bold": L("粗体"), "italic": L("斜体"), "codeMark": L("代码"), "link": L("链接"), "openLink": L("打开链接"), "typeSlash": L("只输入这个符号"),
            "drawing": L("正在画图…"), "writing": L("正在写…"), "dismiss": L("关闭"), "suggestion": L("AI 建议"), "accept": L("采用"), "discard": L("放弃"), "tag": L("标签"), "addTag": L("添加标签"),
            "removeTag": L("移除标签"), "addDiagram": L("添加图表"), "tasks": L("待办"), "item": L("第 %d 项"), "topic": L("中心主题"), "column": L("列 %d"), "addHighlight": L("加一条要点"), "addTask": L("加一条待办"),
        ]
        for kind in Diagram.Kind.allCases { strings[kind.rawValue] = kind.title }
        return strings
    }

    // MARK: Files

    fileprivate func file(_ url: URL) -> URL? {
        guard url.host() == "frame" else {
            let name = url.lastPathComponent
            return ["editor.html", "editor.css", "editor.js"].contains(name) ? Bundle.main.url(forResource: name, withExtension: nil) : nil
        }
        return document.frame("\(document.id)/\(url.lastPathComponent)").map { library.frameURL($0, of: document.id) }
    }
}

/// The web view keeps these, and they must not keep the editor.
private final class Handlers: NSObject, WKURLSchemeHandler, WKScriptMessageHandler, WKNavigationDelegate {
    weak var editor: NoteEditor?

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if let body = message.body as? [String: Any] { editor?.receive(body) }
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let file = editor?.file(url), let data = try? Data(contentsOf: file) else { return task.didFailWithError(URLError(.fileDoesNotExist)) }
        let type = ["html": "text/html", "css": "text/css", "js": "text/javascript", "png": "image/png"][file.pathExtension] ?? "image/jpeg"
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type + (type.hasPrefix("text") ? "; charset=utf-8" : ""), "Content-Length": "\(data.count)"])!)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    /// The page never goes anywhere else.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy { action.request.url?.scheme == "omni" ? .allow : .cancel }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }
}

private final class PageView: WKWebView {
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        let unwanted = ["Reload", "OpenLink", "OpenLinkInNewWindow", "DownloadLinkedFile", "GoBack", "GoForward", "OpenImageInNewWindow", "DownloadImage", "CopyImage"].map { "WKMenuItemIdentifier" + $0 }
        menu.items.removeAll { unwanted.contains($0.identifier?.rawValue ?? "") }
    }
}
