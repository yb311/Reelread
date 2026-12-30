import AVFoundation
import SQLite3
import PDFKit
import XCTest
@testable import OmniVideo

@MainActor
final class PipelineTests: XCTestCase {
    private var folder: URL!
    private var notesRequest = ""
    private var notesRequests: [String] = []
    private var stillsRequest = ""
    private var holdsSecondPart = false
    private var watchRequest = ""

    override func setUp() async throws {
        folder = Fixtures.folder()
        FakeGemini.log = []
        UserDefaults.standard.removeObject(forKey: "queuePaused")
        Localizer.language = .zh
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func settings(key: String) -> AppSettings {
        let suite = "omni-tests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, testKey: key)
        settings.noteLanguage = "zh"
        settings.translatesSubtitles = true
        return settings
    }

    /// Generous, because Macs at GitHub are several times slower.
    private func wait(_ seconds: Double = 300, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: Database

    func testDatabaseRoundTripAndSearch() throws {
        let library = try Library(root: folder)
        var item = MediaItem(title: "机器学习", path: "/x.mp4")
        item.tags = ["统计"]
        library.insert(item)
        let frame = Frame(id: "f", time: 12, file: "1.jpg")
        try library.db.replaceFrames([frame], for: item.id)
        try library.db.replaceScreen([ScreenLine(start: 12, end: 15, place: 0, text: "贝叶斯公式 100%")], for: item.id)
        try library.db.replaceLines([TranscriptLine(id: "l", start: 3, end: 5, speaker: "老师", text: "先看先验概率")], for: item.id)
        try library.db.save(Note(overview: "概述", highlights: [], actions: [], sections: [NoteSection(start: 7, title: "后验", body: "正文")]), for: item.id)

        XCTAssertEqual(try library.db.search("贝叶斯", source: nil).map(\.time), [12])
        XCTAssertEqual(try library.db.search("先验", source: nil).first?.source, .speech, "two-character words are found")
        XCTAssertEqual(try library.db.search("后验 正文", source: .note).count, 1, "all words must match")
        XCTAssertEqual(try library.db.search("统计", source: nil).first?.source, .title)
        XCTAssertEqual(try library.db.search("0%", source: nil).count, 1)
        XCTAssertEqual(try library.db.search("_", source: nil).count, 0, "wildcards are literal")

        // Saving the item again must not delete what belongs to it.
        library.update(item.id) { $0.title = "新标题" }
        XCTAssertEqual(try library.db.frames(item.id), [frame])

        let reopened = try Library(root: folder)
        XCTAssertEqual(reopened.items.first?.title, "新标题")
        XCTAssertEqual(reopened.items.first?.tags, ["统计"])
        reopened.remove([item.id])
        XCTAssertTrue(try reopened.db.search("先验", source: nil).isEmpty)
        XCTAssertTrue(try reopened.db.lines(item.id).isEmpty)
    }

    func testDeletingAFolderKeepsItsVideos() throws {
        let library = try Library(root: folder)
        let group = library.addFolder("A")
        var item = MediaItem(title: "t", path: "/x")
        item.folderID = group.id
        library.insert(item)
        library.deleteFolder(group.id)
        XCTAssertEqual(library.items.count, 1)
        XCTAssertNil(library.items[0].folderID)
    }

    func testEditingAndUndo() throws {
        let library = try Library(root: folder)
        let item = MediaItem(title: "t", path: "/x")
        library.insert(item)
        try library.db.replaceLines([("a", "A", "你好"), ("b", "A", "世界"), ("c", "B", "再见")].enumerated().map { n, l in
            TranscriptLine(id: l.0, start: Double(n), end: Double(n) + 1, speaker: l.1, text: l.2)
        }, for: item.id)
        let document = VideoDocument(id: item.id, library: library)
        document.merge(["a", "b"])
        XCTAssertEqual(document.lines.map(\.text), ["你好世界", "再见"])
        XCTAssertEqual(document.lines[0].end, 2)
        document.renameSpeaker("A", to: "小明")
        document.setSpeaker("小红", for: ["c"])
        XCTAssertEqual(try library.db.lines(item.id).map(\.speaker), ["小明", "小红"], "edits are saved")
        document.delete(["c"])
        for _ in 0..<4 { document.undo() }
        XCTAssertEqual(document.lines.map(\.text), ["你好", "世界", "再见"])
        XCTAssertEqual(try library.db.lines(item.id).map(\.speaker), ["A", "A", "B"], "undo is saved too")
        XCTAssertFalse(document.canUndo)
    }

    func testLibrariesFromTheFirstVersionAreUpgraded() throws {
        let file = folder.appendingPathComponent("library.sqlite")
        var handle: OpaquePointer?
        sqlite3_open(file.path, &handle)
        let long = "The colonists were not happy about the taxes, and they threw the tea into the harbour because nobody had asked them first."
        let sql = """
        CREATE TABLE folders (id TEXT PRIMARY KEY, name TEXT NOT NULL);
        CREATE TABLE items (id TEXT PRIMARY KEY, title TEXT NOT NULL, path TEXT NOT NULL, bookmark BLOB, duration REAL NOT NULL, has_video INTEGER NOT NULL, file_size INTEGER NOT NULL,
          added_at REAL NOT NULL, kind TEXT NOT NULL, kind_manual INTEGER NOT NULL, folder_id TEXT, tags TEXT NOT NULL, status TEXT NOT NULL, error TEXT, cover TEXT, last_position REAL NOT NULL,
          overview TEXT NOT NULL, mode TEXT NOT NULL, checkpoint TEXT);
        CREATE TABLE frames (id TEXT PRIMARY KEY, item_id TEXT NOT NULL, time REAL NOT NULL, file TEXT NOT NULL, text TEXT NOT NULL);
        CREATE TABLE lines (id TEXT PRIMARY KEY, item_id TEXT NOT NULL, start REAL NOT NULL, end REAL NOT NULL, speaker TEXT NOT NULL, text TEXT NOT NULL);
        CREATE TABLE notes (item_id TEXT PRIMARY KEY, json BLOB NOT NULL);
        CREATE TABLE chat (seq INTEGER PRIMARY KEY, id TEXT NOT NULL, scope TEXT NOT NULL, from_user INTEGER NOT NULL, text TEXT NOT NULL);
        CREATE TABLE search (id INTEGER PRIMARY KEY, item_id TEXT NOT NULL, source TEXT NOT NULL, time REAL NOT NULL, text TEXT NOT NULL);
        INSERT INTO items VALUES ('v','Old','/x.mp4',NULL,20,1,1,0,'lecture',0,NULL,'[]','ready',NULL,NULL,0,'','both',NULL);
        INSERT INTO frames VALUES ('v/1','v',4,'1.jpg','Tea');
        INSERT INTO lines VALUES ('a','v',10,18,'A','\(long)'), ('b','v',18,19,'A','Short.');
        PRAGMA user_version = 1;
        """
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)

        for _ in 0..<2 {
            let library = try Library(root: folder)
            XCTAssertEqual(library.items.first?.title, "Old")
            XCTAssertEqual(try library.db.frames("v"), [Frame(id: "v/1", time: 4, file: "1.jpg")])
            XCTAssertEqual(try library.db.lines("v").map(\.text).joined(separator: " "), long + " Short.")
            XCTAssertEqual(try library.db.lines("v").count, 3)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("library.v1.sqlite").path), "the old library is kept")
    }

    func testDiagramsCanBeAddedToExistingNotes() async throws {
        var prompt = "", reply = ""
        FakeGemini.handler = { _, body in
            prompt = String(decoding: body, as: UTF8.self)
            return (200, [:], ["candidates": [["content": ["parts": [["text": reply]]]]]])
        }
        let library = try Library(root: folder), item = MediaItem(title: "t", path: "/x", duration: 60)
        library.insert(item)
        try library.db.replaceScreen([ScreenLine(start: 5, end: 8, place: 0, text: "Growth 42%")], for: item.id)
        try library.db.save(Note(overview: "o", highlights: [], actions: [], sections: [NoteSection(id: "s", start: 0, title: "One", body: "Body")]), for: item.id)
        let document = VideoDocument(id: item.id, library: library), settings = settings(key: "test-key")

        reply = "```json\n{\"kind\":\"timeline\",\"title\":\"T\",\"items\":[{\"label\":\"A\",\"mark\":\"1803\"},{\"label\":\"B\",\"mark\":\"1812\"}]}\n```"
        document.draw(.timeline, for: "s", ai: FakeGemini.ai(), settings: settings)
        try await wait(10) { document.drawing.isEmpty }
        XCTAssertTrue(prompt.contains("Growth 42%"), "the AI sees what is on screen")
        XCTAssertEqual(try library.db.note(item.id)?.sections[0].diagrams?.map(\.kind), [.timeline])

        reply = "{}"
        document.draw(nil, for: nil, ai: FakeGemini.ai(), settings: settings)
        try await wait(10) { document.drawing.isEmpty }
        XCTAssertNotNil(document.drawingErrors[""])
        XCTAssertNil(document.note?.diagrams)
        document.undo()
        XCTAssertNil(document.note?.sections[0].diagrams)
    }

    func testDiagramsGoWhereTheyWereAskedFor() async throws {
        var prompt = "", reply = #"{"kind":"timeline","title":"T","items":[{"label":"A","mark":"1803"},{"label":"B","mark":"1812"}]}"#
        FakeGemini.handler = { _, body in
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            prompt = (((json?["contents"] as? [[String: Any]])?.first?["parts"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            return (200, [:], ["candidates": [["content": ["parts": [["text": reply]]]]]])
        }
        let library = try Library(root: folder), item = MediaItem(title: "t", path: "/x", duration: 60)
        library.insert(item)
        try library.db.save(Note(overview: "o", highlights: [], actions: [], sections: [
            NoteSection(id: "s", start: 0, title: "One", body: "First\n\nSecond"), NoteSection(id: "u", start: 30, title: "Two", body: "Third\n\nFourth")]), for: item.id)
        let document = VideoDocument(id: item.id, library: library), settings = settings(key: "test-key")

        document.draw(nil, for: "s", at: 2, ai: FakeGemini.ai(), settings: settings)
        XCTAssertNotNil(document.drawingPlaces["s"])
        // Edited while the diagram is being drawn.
        document.editSection("s") { $0.body = "New\n\nFirst\n\nSecond" }
        try await wait(10) { document.drawing.isEmpty }
        XCTAssertTrue(prompt.contains("First\n\n\(Prompts.diagramPlace)\n\nSecond"), "the AI knows where it goes")
        let diagram = try XCTUnwrap(document.note?.sections[0].diagrams?.first), line = "![](\(diagram.ref))"
        XCTAssertEqual(document.note?.sections[0].body, "New\n\nFirst\n\n\(line)\n\nSecond")
        XCTAssertNil(document.drawingPlaces["s"])

        document.undo()
        XCTAssertEqual(document.note?.sections[0].body, "New\n\nFirst\n\nSecond", "one step for the drawing and its place")
        XCTAssertNil(document.note?.sections[0].diagrams)

        reply = "{}"
        document.draw(nil, for: "s", at: 0, ai: FakeGemini.ai(), settings: settings)
        try await wait(10) { document.drawing.isEmpty }
        XCTAssertNotNil(document.drawingErrors["s"])
        XCTAssertEqual(document.drawingPlaces["s"]?.line(in: document.note!.sections[0].body), 0, "the error is shown there")
        document.dismissDrawingError("s")
        XCTAssertNil(document.drawingPlaces["s"])
    }

    /// The page itself, as it runs in the app.
    func testWritingInTheNotes() async throws {
        let library = try Library(root: folder), item = MediaItem(title: "t", path: "/x", duration: 60)
        library.insert(item)
        let map = Diagram(kind: .mindmap, title: "M", items: [.init(id: "0", label: "root"), .init(id: "1", parent: "0", label: "a"), .init(id: "2", parent: "0", label: "b")])
        try library.db.save(Note(overview: "o", highlights: [.init(id: "h", text: "point")], actions: [], sections: [
            NoteSection(id: "s", start: 0, title: "One", body: "First\n\nSecond"), NoteSection(id: "u", start: 30, title: "Two", body: "| a | b |\n| --- | --- |\n| 1 | 2 |")], diagrams: [map]), for: item.id)
        let document = VideoDocument(id: item.id, library: library), editor = NoteEditor(document: document, library: library)
        func run(_ script: String) async throws { _ = try await editor.webView.callAsyncJavaScript(script, contentWorld: .page) }
        /// Puts the cursor behind `text` and presses keys or types.
        func write(after text: String, _ keys: String...) async throws {
            try await run("""
                const v = omni.view; let at = null
                v.state.doc.descendants((n, p) => { if (at === null && n.isText && n.text.includes(\(quoted(text)))) at = p + n.text.indexOf(\(quoted(text))) + \(text.count) })
                v.dispatch(v.state.tr.setSelection(v.state.selection.constructor.near(v.state.doc.resolve(at), -1)))
                for (const k of \(String(decoding: try JSONEncoder().encode(keys), as: UTF8.self))) {
                    if (["Enter", "Tab", "Backspace"].includes(k)) v.someProp("handleKeyDown", f => f(v, new KeyboardEvent("keydown", { key: k, code: k })))
                    else for (const c of k) { const { from, to } = v.state.selection; if (!v.someProp("handleTextInput", f => f(v, from, to, c, () => v.state.tr.insertText(c, from, to)))) v.dispatch(v.state.tr.insertText(c, from, to)) }
                }
                """)
        }
        func quoted(_ s: String) -> String { "\"\(s)\"" }
        func saved(_ done: @escaping (Note) -> Bool) async throws { try await wait(5) { document.note.map(done) == true }; XCTAssertEqual(try library.db.note(item.id), document.note) }

        try await wait(10) { editor.webView.isLoading == false }
        try await wait(5) { document.note != nil }
        try await Task.sleep(for: .milliseconds(300))
        try await write(after: "First", " part", "Enter", "- item", "Enter", "next", "Enter", "Enter", "end")
        try await saved { $0.sections[0].body == "First part\n\n- item\n- next\n\nend\n\nSecond" }
        try await write(after: "2", "Tab", "3", "Tab", "4")
        try await saved { $0.sections[1].body == "| a | b |\n| --- | --- |\n| 1 | 2 |\n| 3 | 4 |" }
        try await write(after: "root", "Enter", "c", "Tab", "d")
        try await saved { $0.diagrams?[0].items.map { $0.label } == ["root", "a", "b", "c", "d"] }
        XCTAssertEqual(document.note?.diagrams?[0].items.last?.parent, document.note?.diagrams?[0].items[3].id)
        try await write(after: "point", "Enter", "more")
        try await saved { $0.highlights.map(\.text) == ["point", "more"] }

        // Something arrives while the text is written, and can be taken back.
        editor.insert(NoteTree.diagram(Diagram(kind: .timeline, title: "T", items: [.init(id: "1", label: "x"), .init(id: "2", label: "y")])), in: "s")
        try await saved { $0.sections[0].diagrams?.count == 1 && $0.sections[0].body.hasSuffix("Second\n\n![](\($0.sections[0].diagrams![0].ref))") }
        XCTAssertTrue(editor.canUndo)
        editor.undo()
        try await saved { $0.sections[0].diagrams == nil }

        // Notes that were made again are not overwritten by what was there before.
        try await write(after: "Second", " old")
        try library.db.save(Note(overview: "again", highlights: [], actions: [], sections: []), for: item.id)
        document.reload()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(document.note?.overview, "again")
        XCTAssertFalse(editor.canUndo)
    }

    // MARK: Media

    /// Whatever is selected and whichever key follows, the notes stay whole: nothing is torn in two, and no part of a diagram stands alone.
    func testNoKeyBreaksTheNotes() async throws {
        let library = try Library(root: folder), item = MediaItem(title: "t", path: "/x", duration: 60)
        library.insert(item)
        let map = Diagram(kind: .mindmap, title: "Map", items: [.init(id: "0", label: "root"), .init(id: "1", parent: "0", label: "north"), .init(id: "2", parent: "1", label: "south")])
        let line = Diagram(kind: .timeline, title: "Line", items: [.init(id: "0", label: "first", detail: "more"), .init(id: "1", label: "second"), .init(id: "2", label: "third")])
        try library.db.save(Note(overview: "Some words\n\nOthers", highlights: [.init(id: "h", text: "point"), .init(id: "i", text: "another")], actions: [], sections: [
            NoteSection(id: "s", start: 0, title: "One", body: "First\n\n- list\n- items\n\n> quoted\n\nLast"), NoteSection(id: "u", start: 30, title: "Two", body: "| a | b |\n| --- | --- |\n| 1 | 2 |\n\nEnd")], diagrams: [map, line]), for: item.id)
        let document = VideoDocument(id: item.id, library: library), editor = NoteEditor(document: document, library: library)
        try await wait(10) { editor.webView.isLoading == false }
        try await Task.sleep(for: .seconds(1))
        let answer = try await editor.webView.callAsyncJavaScript("""
            const v = omni.view, base = v.state, bad = new Set(), blocks = [], send = v.props.dispatchTransaction
            let first = null
            base.doc.descendants((n, p) => { if (n.isTextblock) { blocks.push([p + 1, p + 1 + n.content.size]); if (n.type.name === "paragraph") first ??= p + 1 } })
            const near = v.state.selection.constructor.near(base.doc.resolve(first)), Text = near.constructor
            const count = d => { const c = { overview: 0, section: 0, diagram: 0, table: 0 }; d.descendants(n => { if (n.type.name in c) c[n.type.name]++ }); return c }
            const key = (k, more) => v.someProp("handleKeyDown", f => f(v, new KeyboardEvent("keydown", { key: k, code: k, cancelable: true, ...more })))
            const type = t => { const { from, to } = v.state.selection; if (!v.someProp("handleTextInput", f => f(v, from, to, t, () => v.state.tr.insertText(t, from, to)))) v.dispatch(v.state.tr.insertText(t, from, to)) }
            const keys = Object.fromEntries(["Enter", "Backspace", "Tab", "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown"].map(k => [k, () => { key(k); type("X") }]))
            const acts = { ...keys, back: () => key("Tab", { shiftKey: true }), type: () => type("X"), words: () => v.pasteText("one\\n\\ntwo"), rich: () => v.pasteHTML("<h2>t</h2><ul><li>x</li></ul>"),
              copy: () => { const { dom } = v.serializeForClipboard(v.state.selection.content()); key("ArrowRight"); v.pasteHTML(dom.innerHTML) } }
            const before = count(base.doc)
            let runs = 0
            v.setProps({ dispatchTransaction: tr => v.updateState(v.state.apply(tr)) })
            blocks.forEach(([a, b], i) => {
              const spans = [[a, a], [b, b], [a, b], ...[1, 2, 3, 5, 8].filter(j => blocks[i + j]).map(j => [Math.min(a + 1, b), Math.min(blocks[i + j][0] + 1, blocks[i + j][1])])]
              spans.forEach(([from, to], kind) => { for (const name in acts) {
                runs++; v.updateState(base)
                const what = name + " at " + base.doc.resolve(from).parent.type.name + " span " + kind
                try {
                  v.dispatch(v.state.tr.setSelection(Text.between(base.doc.resolve(from), base.doc.resolve(to)))); acts[name](); v.state.doc.check()
                  const after = count(v.state.doc), whole = { overview: 0, section: 0, diagram: 0, table: 0 }
                  if (name === "copy") base.doc.nodesBetween(from, to, (n, p) => { if (n.type.name in whole && p >= from && p + n.nodeSize <= to) whole[n.type.name]++ })
                  for (const t in before) if (after[t] > before[t] + whole[t] || kind < 3 && after[t] < before[t]) bad.add(what + ": " + t + " " + before[t] + " > " + after[t])
                } catch (e) { bad.add(what + ": " + e.message) }
              } })
            })
            v.setProps({ dispatchTransaction: send }); v.updateState(base)
            return [String(runs), ...bad]
            """, contentWorld: .page) as? [String] ?? []
        XCTAssertGreaterThan(Int(answer.first ?? "") ?? 0, 1500)
        XCTAssertEqual(Array(answer.dropFirst()), [])
    }

    /// Notes appear in a video that was opened before they were written, and new ones replace those shown, whichever tab is open.
    func testNotesAppearWhenTheyAreWrittenLater() async throws {
        let library = try Library(root: folder), item = MediaItem(title: "t", path: "/x", duration: 60)
        library.insert(item)
        func open() async throws -> (VideoDocument, NoteEditor) {
            let document = VideoDocument(id: item.id, library: library), editor = NoteEditor(document: document, library: library)
            try await wait(10) { editor.webView.isLoading == false }
            try await Task.sleep(for: .seconds(1))
            return (document, editor)
        }
        func write(_ text: String, _ document: VideoDocument) throws {
            try library.db.save(Note(overview: text, highlights: [.init(id: "h", text: "point")], actions: [], sections: []), for: item.id)
            document.reload()
        }
        // What the notes pane does when it comes on screen.
        func show(_ editor: NoteEditor, _ heading: String, numbered: Bool = false) {
            editor.show(header: .init(title: "t", kind: heading, length: "1", tags: []), isNumbered: numbered, highlights: heading, states: [])
        }
        func page(_ editor: NoteEditor) async throws -> [String] {
            try await Task.sleep(for: .milliseconds(300))
            return try await editor.webView.callAsyncJavaScript("""
                return [document.querySelector(".overview")?.textContent ?? "nothing", getComputedStyle(document.documentElement).getPropertyValue("--highlights"), String(document.body.classList.contains("numbered"))]
                """, contentWorld: .page) as? [String] ?? []
        }
        // Opened while the notes are still being written.
        let (document, editor) = try await open()
        try write("First words", document)
        show(editor, "Points")
        var shown = try await page(editor)
        XCTAssertEqual(shown, ["First words", "\"Points\"", "false"])
        // Made again, and found to be of another kind.
        try write("Second words", document)
        show(editor, "Conclusions", numbered: true)
        shown = try await page(editor)
        XCTAssertEqual(shown, ["Second words", "\"Conclusions\"", "true"])
        // Made again before the notes were looked at.
        let (later, other) = try await open()
        try write("Third words", later)
        show(other, "Points")
        shown = try await page(other)
        XCTAssertEqual(shown, ["Third words", "\"Points\"", "false"])
        // The page starts anew when its process was ended by the system.
        other.webView.reload()
        try await Task.sleep(for: .seconds(1))
        shown = try await page(other)
        XCTAssertEqual(shown, ["Third words", "\"Points\"", "false"])
    }

    /// Wherever a picture is let go, it lands as the mark showed it: on a line of its own, beside the text or next to another picture. Without a mark nothing changes.
    func testAPictureLandsWhereTheMarkShowsIt() async throws {
        let library = try Library(root: folder), item = MediaItem(title: "t", path: "/x", duration: 60)
        library.insert(item)
        let long = String(repeating: "Some words of the notes. ", count: 12)
        try library.db.save(Note(overview: "Words", highlights: [.init(id: "h", text: "point")], actions: [], sections: [
            NoteSection(id: "s", start: 0, title: "One", body: "\(long)\n\n- list\n- items\n\nLast"), NoteSection(id: "u", start: 30, title: "Two", body: "| a | b |\n| --- | --- |\n| 1 | 2 |\n\n\(long)")]), for: item.id)
        let document = VideoDocument(id: item.id, library: library), editor = NoteEditor(document: document, library: library)
        // Wide enough for a picture beside the text, also where scroll bars take up room.
        editor.webView.setFrameSize(CGSize(width: 760, height: 600))
        try await wait(10) { editor.webView.isLoading == false }
        try await Task.sleep(for: .seconds(1))
        let answer = try await editor.webView.callAsyncJavaScript("""
            const v = omni.view, send = v.props.dispatchTransaction, start = v.state, { still, section } = start.schema.nodes, bad = new Set(), kinds = { none: 0, line: 0, side: 0, next: 0 }
            v.setProps({ dispatchTransaction: tr => v.updateState(v.state.apply(tr)) })
            const ends = []; start.doc.descendants((n, p) => { if (n.type === section) ends.push(p + n.nodeSize - 1) })
            const tr = start.tr, picture = (id, side) => still.createAndFill({ id, side })
            tr.insert(ends[1], [picture("c", false)]); tr.insert(ends[0], [picture("a", false), picture("b", false)]); v.dispatch(tr)
            const base = v.state, find = id => { let at = null; v.state.doc.descendants((n, p) => { if (n.type === still && n.attrs.id === id) at = p }); return at }
            const words = d => { const t = []; d.descendants(n => { if (n.isTextblock && n.content.size) t.push(n.textContent) }); return t.sort().join("|") }
            const fire = (to, type, x, y) => to.dispatchEvent(new MouseEvent(type, { bubbles: true, cancelable: true, clientX: x, clientY: y, buttons: type === "mouseup" ? 0 : 1 }))
            let runs = 0
            for (const id of ["a", "b", "c"]) for (let down = 0; down < v.dom.getBoundingClientRect().height; down += 17) for (const across of [.2, .5, .75, .95]) {
              v.updateState(base); runs++
              const held = v.nodeDOM(find(id)).querySelector(".picture"), r = held.getBoundingClientRect(), box = v.dom.querySelector(".section > .body").getBoundingClientRect()
              const x = box.left + box.width * across, y = v.dom.getBoundingClientRect().top + down
              fire(held, "mousedown", r.left + 9, r.top + 9); fire(v.dom, "mousemove", x, y)
              const mark = document.querySelector(".landing"), shown = mark.classList.contains("on") ? ["line", "side", "next"].find(k => mark.classList.contains(k)) : "none"
              fire(v.dom, "mouseup", x, y); kinds[shown]++
              const $at = v.state.doc.resolve(find(id)), got = v.state.doc.eq(base.doc) ? "none" : $at.parent.type.name === "row" ? "next" : $at.nodeAfter.attrs.side ? "side" : "line"
              if (got !== shown) bad.add(id + ": " + shown + " became " + got)
              if (words(v.state.doc) !== words(base.doc) || ["a", "b", "c"].some(i => find(i) === null)) bad.add(id + ": something was lost")
              try { v.state.doc.check() } catch (e) { bad.add(id + ": " + e.message) }
            }
            v.updateState(start); v.setProps({ dispatchTransaction: send })
            return [String(runs), ...Object.keys(kinds).filter(k => !kinds[k]).map(k => "never " + k), ...bad]
            """, contentWorld: .page) as? [String] ?? []
        XCTAssertGreaterThan(Int(answer.first ?? "") ?? 0, 300)
        XCTAssertEqual(Array(answer.dropFirst()), [])
    }

    func testExtractsOneStillPerSlideAndReadsIt() async throws {
        let video = folder.appendingPathComponent("v.mp4")
        try await Fixtures.slides(["Bayes Theorem", "Gradient Descent", "神经网络"], seconds: 4, to: video)
        let info = try await MediaTools.probe(video)
        XCTAssertEqual(info.duration, 12, accuracy: 0.3)
        XCTAssertTrue(info.hasVideo && !info.hasAudio)
        let frames = try await MediaTools.extractFrames(from: video, duration: info.duration, itemID: "x", to: folder.appendingPathComponent("f")) { _ in }
        XCTAssertEqual(frames.count, 3)
        let lines = try await readText(video, info.duration)
        XCTAssertEqual(lines.map(\.text), ["Bayes Theorem", "Gradient Descent", "神经网络"])
        for (n, line) in lines.enumerated() {
            XCTAssertEqual(line.start, Double(n) * 4, accuracy: 0.6)
            XCTAssertEqual(line.end, Double(n + 1) * 4, accuracy: 0.6)
        }
    }

    func testAudioIsCutAtTheQuietMoment() async throws {
        let audio = folder.appendingPathComponent("a.wav"), out = folder.appendingPathComponent("o.m4a")
        try Fixtures.tone(seconds: 100, gap: 23...24, to: audio)
        let found = try await MediaTools.audioChunk(from: audio, start: 0, length: 15, duration: 100, to: out)
        let chunk = try XCTUnwrap(found)
        XCTAssertEqual(chunk.end, 23.5, accuracy: 0.6)
        XCTAssertFalse(chunk.isSilent)
        let written = try await MediaTools.probe(out)
        XCTAssertEqual(written.duration, chunk.end, accuracy: 0.3)
        // The rest is short enough to be taken in one go.
        let rest = try await MediaTools.audioChunk(from: audio, start: chunk.end, length: 30, duration: 100, to: out)
        XCTAssertEqual(rest?.end, 100)
        let none = try await MediaTools.audioChunk(from: audio, start: 100, length: 30, duration: 100, to: out)
        XCTAssertNil(none)
    }

    func testSilenceIsRecognized() async throws {
        let audio = folder.appendingPathComponent("a.wav")
        try Fixtures.tone(seconds: 5, amplitude: 0, to: audio)
        let chunk = try await MediaTools.audioChunk(from: audio, start: 0, length: 60, duration: 5, to: folder.appendingPathComponent("o.m4a"))
        XCTAssertEqual(chunk?.isSilent, true)
    }

    private func readText(_ url: URL, _ duration: Double) async throws -> [ScreenLine] {
        var all: [ScreenLine] = []
        try await ScreenReader.read(url, duration: duration) { _ in } save: { lines, _, _ in all += lines }
        return all
    }

    // MARK: Long recordings

    func testTextOnScreenIsSavedInParts() throws {
        let library = try Library(root: folder), item = MediaItem(title: "t", path: "/x", duration: 7200)
        library.insert(item)
        func line(_ start: Double, _ end: Double, _ text: String) -> ScreenLine { ScreenLine(start: start, end: end, place: 0, text: text) }
        try library.db.addScreen([line(10, 20, "Alpha"), line(1790, 1800, "Beta")], from: 0, progress: 1800, for: item.id)
        XCTAssertEqual(try library.db.textProgress(item.id), 1800)
        try library.db.addScreen([line(1800, 1830, "Beta"), line(1900, 1910, "Alpha")], from: 1800, progress: 0, for: item.id)
        XCTAssertEqual(try library.db.screen(item.id), [line(10, 20, "Alpha"), line(1790, 1830, "Beta"), line(1900, 1910, "Alpha")], "a line that stays is one line")
        XCTAssertEqual(try library.db.search("Beta", source: .screen).count, 1)
        try library.db.addScreen([line(1, 2, "New")], from: 0, progress: 0, for: item.id)
        XCTAssertEqual(try library.db.screen(item.id).map(\.text), ["New"], "reading again replaces everything")
        XCTAssertEqual(try library.db.search("Beta", source: .screen).count, 0)
    }

    func testTranscriptsGrowWithoutRewriting() throws {
        let library = try Library(root: folder), item = MediaItem(title: "t", path: "/x", duration: 7200)
        library.insert(item)
        func line(_ id: String, _ start: Double, _ end: Double) -> TranscriptLine { TranscriptLine(id: id, start: start, end: end, speaker: "A", text: "word \(id)") }
        try library.db.replaceLines([line("a", 1, 3), line("b", 1198, 1206)], for: item.id)
        try library.db.append([line("c", 1201, 1204)], from: 1200, to: item.id)
        XCTAssertEqual(try library.db.lines(item.id).map(\.end), [3, 1201, 1204], "subtitles do not overlap")
        try library.db.setTranslations(["c": "词"], for: item.id)
        XCTAssertEqual(try library.db.search("词", source: .speech).map(\.time), [1201])
        XCTAssertEqual(try library.db.search("word", source: .speech).count, 3)
    }

    /// A real file of two and a half hours, stopped in the middle.
    func testALongVideoIsWorkedThroughInParts() async throws {
        answer(polls: 1)
        let library = try Library(root: folder.appendingPathComponent("lib")), settings = settings(key: "test-key")
        settings.translatesSubtitles = false
        let processor = Processor(library: library, settings: settings) { _ in FakeGemini.client() }
        processor.notifies = false
        let short = try await makeVideo(), long = folder.appendingPathComponent("long.mp4")
        try await Fixtures.loop(short, until: 9000, to: long)
        let id = library.add(long, mode: .both, folder: nil)
        holdsSecondPart = true
        processor.kick()
        try await wait(150) { self.notesRequests.count == 2 && (try? library.db.checkpoint(id).pendingJob) ?? nil != nil }
        processor.setPaused(true)
        try await wait { processor.activity == nil }
        XCTAssertNil(try library.db.note(id), "nothing half finished is shown")
        XCTAssertEqual(try library.db.checkpoint(id).draft?.overviews.count, 1)
        holdsSecondPart = false
        processor.setPaused(false)
        try await wait(60) { ![.queued, .working].contains(library.item(id)!.status) }

        XCTAssertEqual(library.item(id)?.status, .ready, library.item(id)?.error ?? "")
        XCTAssertEqual(notesRequests.count, 3, "no part is written twice")
        XCTAssertTrue(notesRequests[1].contains("This is part 2 of a longer recording") && notesRequests[1].contains("they ended with"))
        let lines = try library.db.lines(id)
        XCTAssertEqual(lines.count, 16)
        XCTAssertGreaterThan(lines.last!.start, 8000)
        XCTAssertTrue(notesRequests.allSatisfy { !$0.contains("[1:3") && !$0.contains("[2:0") }, "times count from the beginning of the part")
        let note = try XCTUnwrap(library.db.note(id))
        XCTAssertEqual(note.overview, "All of it")
        XCTAssertEqual(note.highlights.first?.time, 7384)
        XCTAssertEqual(note.sections.count, 3)
        XCTAssertEqual(note.sections[0].start, 0)
        XCTAssertEqual(note.sections[1].start, 3000, accuracy: 200)
        XCTAssertEqual(note.sections[2].start, 6000, accuracy: 200)
        XCTAssertEqual(Set(note.sections.flatMap(\.frameIDs)).count, note.sections.flatMap(\.frameIDs).count)
        XCTAssertGreaterThan(try library.db.screen(id).last?.end ?? 0, 8900, "text is read to the end")
        XCTAssertNil(try library.db.checkpoint(id).draft)
    }

    func testTheAIPicksAmongAllSlides() async throws {
        answer(polls: 1)
        let library = try Library(root: folder.appendingPathComponent("lib")), settings = settings(key: "test-key")
        settings.translatesSubtitles = false
        let processor = Processor(library: library, settings: settings) { _ in FakeGemini.client() }
        processor.notifies = false
        let words = ["Apple", "River", "Quartz", "Bridge", "Tulip", "Rocket", "Violin", "Desert", "Magnet", "Castle", "Turtle", "Lantern", "Walnut", "Comet", "Harbor", "Pepper"]
        let silent = folder.appendingPathComponent("s.mp4"), tone = folder.appendingPathComponent("t.wav"), video = folder.appendingPathComponent("v.mp4")
        try await Fixtures.slides(words, seconds: 4, to: silent)
        try Fixtures.tone(seconds: 64, to: tone)
        try await Fixtures.combine(silent, tone, to: video)
        // Chosen at import: the video goes along from the start, with everything else.
        let id = library.add(video, mode: .both, folder: nil, watches: true)
        processor.kick()
        try await wait { ![.queued, .working].contains(library.item(id)!.status) }
        XCTAssertEqual(library.item(id)?.status, .ready, library.item(id)?.error ?? "")
        XCTAssertTrue(stillsRequest.contains("C3 at") && stillsRequest.contains("Quartz") && stillsRequest.contains(#""resolution":"ultra_high""#))
        XCTAssertEqual(words.filter { !stillsRequest.contains(": \($0)") }, [], "every slide is a candidate, however alike they look")
        XCTAssertEqual(notesRequest.components(separatedBy: #""type":"image""#).count - 1, 3, "only what was picked")
        for part in [#""type":"video""#, "TRANSCRIPT", "ON SCREEN", "WATCH IT"] { XCTAssertTrue(notesRequest.contains(part), part) }
        XCTAssertEqual(try library.db.note(id)?.sections.first?.frameIDs.count, 1)
        XCTAssertNil(try library.db.checkpoint(id).stills)
        XCTAssertTrue(MediaTools.keptSamples(in: library.framesDirectory(id)).isEmpty, "only needed until the stills are picked")
    }

    func testAFailedFirstWatchCanBeContinued() async throws {
        answer(polls: 1)
        let good = FakeGemini.handler
        FakeGemini.handler = { request, body in request.url!.path == "/put" && FakeGemini.log.filter { $0 == "POST /put" }.count > 1 ? (403, [:], [:]) : good(request, body) }
        let library = try Library(root: folder.appendingPathComponent("lib"))
        let processor = Processor(library: library, settings: settings(key: "test-key")) { _ in FakeGemini.client() }
        processor.notifies = false
        let id = library.add(try await makeVideo(), mode: .both, folder: nil, watches: true)
        processor.kick()
        try await wait { ![.queued, .working].contains(library.item(id)!.status) }
        XCTAssertEqual(library.item(id)?.status, .failed, "without notes it is not finished")
        FakeGemini.handler = good
        processor.enqueue([id])
        try await wait { ![.queued, .working].contains(library.item(id)!.status) }
        XCTAssertEqual(library.item(id)?.status, .ready)
        XCTAssertTrue(notesRequest.contains(#""type":"video""#), "the choice is remembered")
    }

    func testALongRecordingIsListenedToInParts() async throws {
        answer(polls: 1)
        let library = try Library(root: folder.appendingPathComponent("lib"))
        let processor = Processor(library: library, settings: settings(key: "test-key")) { _ in FakeGemini.client() }
        processor.notifies = false
        let tone = folder.appendingPathComponent("t.wav"), long = folder.appendingPathComponent("long.m4a")
        try Fixtures.tone(seconds: 60, to: tone)
        let short = try await MediaTools.audioChunk(from: tone, start: 0, length: 60, duration: 60, to: folder.appendingPathComponent("s.m4a"))!.url
        try await Fixtures.loop(short, until: 9000, types: [.audio], to: long)
        let id = library.add(long, mode: .notesOnly, folder: nil)
        processor.kick()
        try await wait { ![.queued, .working].contains(library.item(id)!.status) }
        XCTAssertEqual(library.item(id)?.status, .ready, library.item(id)?.error ?? "")
        XCTAssertEqual(FakeGemini.log.filter { $0 == "POST /put" }.count, 3, "one upload for each part")
        XCTAssertTrue(notesRequests.allSatisfy { $0.contains(#""type":"audio""#) })
        XCTAssertEqual(try library.db.note(id)?.sections.count, 3)
        XCTAssertEqual(try library.db.note(id)?.overview, "All of it")
    }

    func testALongStretchIsWatchedInParts() async throws {
        answer(polls: 1)
        let library = try Library(root: folder.appendingPathComponent("lib"))
        let processor = Processor(library: library, settings: settings(key: "test-key")) { _ in FakeGemini.client() }
        processor.notifies = false
        let long = folder.appendingPathComponent("long.mp4")
        try await Fixtures.loop(try await makeVideo(), until: 5600, to: long)
        let id = library.add(long, mode: .both, folder: nil)
        library.update(id) { $0.duration = 5600; $0.status = .ready }
        try library.db.save(Checkpoint(framesDone: true, transcriptDone: true, notesDone: true, textDone: true, translationDone: true), for: id)
        processor.watch(id, 0...5600, isWhole: false)
        try await wait(1200) { library.item(id)!.status == .ready }
        XCTAssertNil(library.problem)
        XCTAssertEqual(FakeGemini.log.filter { $0 == "POST /put" }.count, 2)
        XCTAssertEqual(try library.db.note(id)?.sections.map(\.start), [1, 2801])
        XCTAssertNil(try library.db.checkpoint(id).watch)
    }

    // MARK: Whole pipeline

    private func makeVideo() async throws -> URL {
        let silent = folder.appendingPathComponent("s.mp4"), tone = folder.appendingPathComponent("t.wav"), video = folder.appendingPathComponent("课程.mp4")
        try await Fixtures.slides(["Alpha", "Beta"], seconds: 4, to: silent)
        try Fixtures.tone(seconds: 8, to: tone)
        try await Fixtures.combine(silent, tone, to: video)
        return video
    }

    private var pointsOut = false, marksFail = false, markRequests: [String] = []

    /// Behaves like Gemini: upload, jobs that take two polls, then results.
    private func answer(polls: Int = 2, failFirst: Bool = false) {
        var asked: [String: Int] = [:], jobs = 0, failed = false
        FakeGemini.handler = { request, body in
            let path = request.url!.path
            XCTAssertEqual(request.url!.query?.contains("test-key") ?? false, false, "the key must not be in the URL")
            if path == "/upload/v1beta/files" { return (200, ["x-goog-upload-url": "https://up.example/put"], [:]) }
            if path == "/put" {
                XCTAssertNil(request.value(forHTTPHeaderField: "x-goog-api-key"))
                return (200, [:], ["file": ["name": "files/1", "uri": "https://g/files/1", "state": "ACTIVE"]])
            }
            if path == "/v1beta/interactions" {
                jobs += 1
                let text = String(decoding: body, as: UTF8.self)
                if text.contains("ONLY WHAT IS IN THE RECORDING") { self.notesRequest = text; self.notesRequests.append(text) }
                if text.contains("You are the picture editor") { self.stillsRequest = text }
                if text.contains("Watch this clip closely") { self.watchRequest = text }
                if text.contains("Point out in the picture") { self.markRequests.append(text) }
                return (200, [:], ["id": (text.contains("How do they find what the text is about") ? "o" : text.contains("Point out in the picture") ? "m" : text.contains("You are the picture editor") ? "p" : text.contains("ABOUT EACH PART") ? "c" : text.contains("Watch this clip closely") ? "w" : text.contains("Transcribe this audio") ? "t" : text.contains("Translate these subtitles") ? "x" : "n") + "\(jobs)"])
            }
            if path.hasPrefix("/v1beta/interactions/"), request.httpMethod == "GET" {
                let id = request.url!.lastPathComponent
                asked[id, default: 0] += 1
                if asked[id]! < polls || (self.holdsSecondPart && self.notesRequests.count == 2 && id.hasPrefix("n")) { return (200, [:], ["status": "in_progress"]) }
                if failFirst, !failed { failed = true; return (200, [:], ["status": "completed", "steps": []]) }
                if id.hasPrefix("w"), self.watchFails { return (200, [:], ["status": "failed", "errors": [["message": "busy"]]]) }
                let result = id.hasPrefix("p") ? #"{"picks":[{"id":"C2","detail":true},{"id":"C5","detail":false},{"id":"C9","detail":false}]}"#
                    : id.hasPrefix("c") ? #"{"overview":"All of it","tags":["all"],"highlights":[{"text":"Late","time":"2:03:04"}],"mindmap":{"kind":"mindmap","title":"","items":[]}}"#
                    : id.hasPrefix("w") ? #"{"sections":[{"start":"0:01","title":"Turn it","body":"- Turn left\n\n![Now](P1)\n![](P2)","pictures":["0:02"]}]}"#
                    : id.hasPrefix("x") ? #"[{"n":1,"text":"第一"},{"n":2,"text":"第二"}]"#
                    : id.hasPrefix("o") ? #"{"marks":[{"a_id":"C1","b_see":"the word Alpha","c_around":"","d_find":"hard"},{"a_id":"C2","b_see":"not worth it","c_around":"","d_find":"at once"}]}"#
                    : id.hasPrefix("m") ? (self.marksFail ? "no" : #"{"marks":[{"a_what":"","b_kind":"box","box_2d":[100,200,500,600],"e_text":"The title"}]}"#)
                    : id.hasPrefix("n") && self.pointsOut ? #"{"kind":"lecture","whole":{"overview":"About","tags":["demo"]},"sections":[{"start":"0:00","title":"Alpha","main":"b","show":{"form":"row","pictures":[{"id":"F1","caption":"One"},{"id":"F2","caption":"Two"}],"text":""}}]}"#
                    : id.hasPrefix("t")
                    ? #"[{"start":"0:01","speaker":"Ann","text":"First"},{"start":"0:05","speaker":"Ann","text":"Second"}]"#
                    : #"{"kind":"lecture","overview":"About","tags":["demo"],"cover":"F2","diagram":{"kind":"timeline","title":"Course","items":[{"id":"1","label":"First","mark":"1803"},{"id":"2","label":"Then","mark":"1819"},{"id":"3","label":"Last","mark":"1845"}]},"highlights":[],"actions":[],"sections":[{"start":"0:00","title":"Alpha","body":"b\n\n![Look](F1)\n\n| x | y |\n|---|---|\n| 1 | 2 |\n\n![](D1)","snippets":[],"diagrams":[{"kind":"bars","title":"Bars","items":[{"id":"1","label":"A","mark":"3"},{"id":"2","label":"B","mark":"5"}]}]}]}"#
                return (200, [:], ["status": "completed", "steps": [["type": "model_output", "content": [["type": "text", "text": result]]]]])
            }
            return (200, [:], [:])
        }
    }

    func testProcessesAVideoFromStartToFinish() async throws {
        answer(failFirst: true)
        let library = try Library(root: folder.appendingPathComponent("lib"))
        let processor = Processor(library: library, settings: settings(key: "test-key")) { _ in FakeGemini.client() }
        processor.notifies = false
        let id = library.add(try await makeVideo(), mode: .both, folder: nil)
        processor.kick()
        try await wait { ![.queued, .working].contains(library.item(id)!.status) }

        let item = library.item(id)!
        XCTAssertEqual(item.status, .ready, item.error ?? "")
        XCTAssertEqual(item.kind, .lecture)
        XCTAssertEqual(item.tags, ["demo"])
        XCTAssertEqual(item.overview, "About")
        XCTAssertEqual(try library.db.frames(id).count, 2)
        XCTAssertEqual(item.coverFrame, try library.db.frames(id).last?.file)
        XCTAssertEqual(try library.db.lines(id).map(\.text), ["First", "Second"])
        XCTAssertEqual(try library.db.note(id)?.sections.first?.frameIDs, [try library.db.frames(id)[0].id])
        XCTAssertEqual(FakeGemini.log.filter { $0 == "POST /v1beta/interactions" }.count, 6, "transcript (retried once after an empty answer), notes, choosing what to mark, marking it, translation")
        XCTAssertTrue(notesRequest.contains("Alpha") && notesRequest.contains("ON SCREEN"), "the AI gets the text in the picture")
        XCTAssertEqual(try library.db.screen(id).map(\.text), ["Alpha", "Beta"])
        XCTAssertEqual(try library.db.lines(id).map(\.translation), ["第一", "第二"])
        XCTAssertEqual(try library.db.note(id)?.diagrams?.first?.items.count, 3)
        XCTAssertEqual(try library.db.note(id)?.diagrams?.first?.kind, .timeline, "the AI decides, it is not always a mind map")
        XCTAssertEqual(try library.db.note(id)?.sections.first?.diagrams?.first?.kind, .bars)
        try await wait(5) { FakeGemini.log.contains("DELETE /v1beta/files/1") }

        // Everything can be exported, and nothing is overwritten.
        let out = folder.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let files = try Exporter.export(item, Set(ExportOutput.allCases), speakers: true, from: library, to: out)
        XCTAssertEqual(files.map(\.lastPathComponent).sorted(), ["课程.docx", "课程.json", "课程.md", "课程.pdf", "课程.srt", "课程.txt", "课程.vtt"].sorted())
        XCTAssertTrue(try FileManager.default.fileExists(atPath: out.appendingPathComponent("课程 images/\(library.db.frames(id)[0].file)").path))
        XCTAssertTrue(try String(contentsOf: out.appendingPathComponent("课程.md"), encoding: .utf8).contains("](%E8%AF%BE%E7%A8%8B%20images/\(library.db.frames(id)[0].file))"))
        XCTAssertGreaterThan(try Data(contentsOf: out.appendingPathComponent("课程.pdf")).count, 2000)
        let markdown = try String(contentsOf: out.appendingPathComponent("课程.md"), encoding: .utf8)
        XCTAssertTrue(markdown.contains("![Look](") && markdown.contains("*Look*") && markdown.contains("| 1 | 2 |"))
        XCTAssertFalse(markdown.contains("](D1)") || markdown.contains("](diagram:"), "placed diagrams are written out")
        let again = try Exporter.export(item, [.text], speakers: true, from: library, to: out)
        XCTAssertEqual(again.first?.lastPathComponent, "课程 2.txt")
    }

    /// The stills are compared; only the chosen ones are looked at again.
    func testStillsAreMarkedWhileTheNotesAreWritten() async throws {
        (pointsOut, markRequests) = (true, [])
        answer()
        let library = try Library(root: folder.appendingPathComponent("lib"))
        let processor = Processor(library: library, settings: settings(key: "test-key")) { _ in FakeGemini.client() }
        processor.notifies = false
        let id = library.add(try await makeVideo(), mode: .both, folder: nil)
        processor.kick()
        try await wait { ![.queued, .working].contains(library.item(id)!.status) }
        XCTAssertEqual(library.item(id)!.status, .ready, library.item(id)!.error ?? "")
        let section = try library.db.note(id)?.sections.first
        XCTAssertEqual(section?.frameIDs.count, 2)
        XCTAssertEqual(markRequests.count, 1, "only what matters is marked")
        XCTAssertTrue(markRequests.first?.contains("the word Alpha") == true)
        XCTAssertEqual(section?.marks, [Placed.ref(section!.frameIDs[0]): [StillMark(kind: .box, x: 0.2, y: 0.1, w: 0.4, h: 0.4, text: "The title")]])
    }

    func testMarkingCanBeTurnedOff() async throws {
        pointsOut = true
        answer()
        let library = try Library(root: folder.appendingPathComponent("lib")), settings = settings(key: "test-key")
        settings.marksStills = false
        let processor = Processor(library: library, settings: settings) { _ in FakeGemini.client() }
        processor.notifies = false
        let id = library.add(try await makeVideo(), mode: .both, folder: nil)
        processor.kick()
        try await wait { ![.queued, .working].contains(library.item(id)!.status) }
        XCTAssertEqual(library.item(id)!.status, .ready, library.item(id)!.error ?? "")
        XCTAssertTrue(markRequests.isEmpty)
        XCTAssertNil(try library.db.note(id)?.sections.first?.marks)
    }

    func testNotesAreKeptWhenMarkingFails() async throws {
        (pointsOut, marksFail) = (true, true)
        answer()
        let library = try Library(root: folder.appendingPathComponent("lib"))
        let processor = Processor(library: library, settings: settings(key: "test-key")) { _ in FakeGemini.client() }
        processor.notifies = false
        let id = library.add(try await makeVideo(), mode: .both, folder: nil)
        processor.kick()
        try await wait { ![.queued, .working].contains(library.item(id)!.status) }
        XCTAssertEqual(library.item(id)!.status, .ready, library.item(id)!.error ?? "")
        XCTAssertEqual(try library.db.note(id)?.sections.first?.frameIDs.count, 2)
        XCTAssertNil(try library.db.note(id)?.sections.first?.marks)
    }

    func testWithoutAKeyStillsAreReadyAndWorkContinuesOnceItIsSet() async throws {
        answer()
        let library = try Library(root: folder.appendingPathComponent("lib"))
        let settings = settings(key: "")
        let processor = Processor(library: library, settings: settings) { _ in FakeGemini.client() }
        processor.notifies = false
        let id = library.add(try await makeVideo(), mode: .both, folder: nil)
        processor.kick()
        try await wait { library.item(id)!.status == .needsKey }
        XCTAssertEqual(try library.db.search("Beta", source: .screen).count, 1)
        XCTAssertTrue(FakeGemini.log.isEmpty, "nothing is sent without a key")

        XCTAssertTrue(settings.setKey("test-key"))
        processor.setupChanged()
        try await wait { library.item(id)!.status == .ready }
        XCTAssertNotNil(try library.db.note(id))
    }

    func testPausingKeepsTheJobAndResumesIt() async throws {
        answer(polls: 1_000_000)
        let library = try Library(root: folder.appendingPathComponent("lib"))
        let settings = settings(key: "test-key")
        settings.translatesSubtitles = false
        let processor = Processor(library: library, settings: settings) { _ in FakeGemini.client() }
        processor.notifies = false
        let id = library.add(try await makeVideo(), mode: .transcriptOnly, folder: nil)
        processor.kick()
        try await wait { (try? library.db.checkpoint(id).pendingJob) ?? nil != nil }
        processor.setPaused(true)
        try await wait { processor.activity == nil }
        XCTAssertEqual(library.item(id)?.status, .queued)
        let job = try library.db.checkpoint(id).pendingJob
        XCTAssertEqual(job, "t1")

        answer()
        FakeGemini.log = []
        processor.setPaused(false)
        try await wait { library.item(id)!.status == .ready }
        XCTAssertFalse(FakeGemini.log.contains("POST /v1beta/interactions"), "the same job is picked up again")
        XCTAssertEqual(try library.db.lines(id).count, 2)
        XCTAssertNil(try library.db.note(id), "only subtitles were asked for")
    }

    func testEarlierVideosAreCaughtUpOnWithoutAskingTheAI() async throws {
        answer()
        let library = try Library(root: folder.appendingPathComponent("lib")), settings = settings(key: "test-key")
        settings.translatesSubtitles = false
        let processor = Processor(library: library, settings: settings) { _ in FakeGemini.client() }
        processor.notifies = false
        let id = library.add(try await makeVideo(), mode: .transcriptOnly, folder: nil)
        processor.kick()
        try await wait { library.item(id)!.status == .ready }
        XCTAssertEqual(try library.db.lines(id).map(\.translation), ["", ""], "translating is off")

        // As left behind by an earlier version.
        try library.db.replaceScreen([], for: id)
        try library.db.save(Checkpoint(framesDone: true, transcriptDone: true, notesDone: true), for: id)
        settings.translatesSubtitles = true
        FakeGemini.log = []
        processor.readMissingText()
        try await wait { library.item(id)!.status == .ready }
        XCTAssertEqual(try library.db.screen(id).map(\.text), ["Alpha", "Beta"])
        XCTAssertTrue(FakeGemini.log.isEmpty, "nothing is sent to the AI")

        processor.redo(.translation, id)
        try await wait { library.item(id)!.status == .ready }
        XCTAssertEqual(try library.db.lines(id).map(\.translation), ["第一", "第二"])
        XCTAssertNil(try library.db.note(id))
    }

    private var watchFails = false

    func testWatchingAPartAddsToTheNotes() async throws {
        answer()
        let library = try Library(root: folder.appendingPathComponent("lib"))
        let processor = Processor(library: library, settings: settings(key: "test-key")) { _ in FakeGemini.client() }
        processor.notifies = false
        let id = library.add(try await makeVideo(), mode: .both, folder: nil)
        processor.kick()
        try await wait { ![.queued, .working].contains(library.item(id)!.status) }
        let before = try XCTUnwrap(library.db.note(id))

        processor.watch(id, 3...8, isWhole: false)
        try await wait { library.item(id)!.status == .ready }
        XCTAssertNil(library.problem)
        let note = try XCTUnwrap(library.db.note(id))
        XCTAssertEqual(note.sections.map(\.title), ["Alpha", "Turn it"])
        XCTAssertEqual(note.sections[0], before.sections[0], "what was there stays")
        XCTAssertEqual(note.sections[1].start, 4, "times are moved to where the clip begins")
        let still = try XCTUnwrap(library.db.frames(id).first { $0.id == note.sections[1].frameIDs.first })
        XCTAssertEqual(still.time, 5)
        XCTAssertTrue(watchRequest.contains(#""type":"video""#) && watchRequest.contains(#""fps":4"#), "a short part is looked at closely")
        XCTAssertTrue(watchRequest.contains("[0:02] Ann: Second"), "speech has the times of the clip")
        XCTAssertNil(try library.db.checkpoint(id).watch)

        // Giving up leaves everything as it was.
        watchFails = true
        processor.watch(id, 0...5, isWhole: false)
        try await wait { library.item(id)!.status == .ready }
        XCTAssertNotNil(library.problem)
        XCTAssertEqual(try library.db.note(id), note)

        // The whole video: notes are written again with the video attached.
        processor.watch(id, 0...library.item(id)!.duration, isWhole: true)
        try await wait { library.item(id)!.status == .ready }
        XCTAssertTrue(notesRequest.contains("WATCH IT") && notesRequest.contains(#""type":"video""#) && notesRequest.contains(#""resolution":"high""#) && notesRequest.contains("TRANSCRIPT") && notesRequest.contains("ON SCREEN"))
        XCTAssertEqual(try library.db.note(id)?.sections.map(\.title), ["Alpha"])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory()).filter { $0.hasPrefix("omnivideo-\(id)") }.isEmpty)
    }

    func testMatroskaIsRepackagedAndClipsAreSmall() async throws {
        let video = try await makeVideo(), mkv = folder.appendingPathComponent("a.mkv"), ffmpeg = Process()
        ffmpeg.executableURL = try XCTUnwrap(Converter.tool, "ffmpeg comes with the app")
        ffmpeg.arguments = ["-loglevel", "error", "-i", video.path, "-c", "copy", mkv.path]
        try ffmpeg.run()
        ffmpeg.waitUntilExit()
        do { _ = try await MediaTools.probe(mkv); XCTFail("macOS should not play this") } catch {}
        let copy = try await MediaTools.convert(mkv, to: folder, name: "copy")
        let info = try await MediaTools.probe(copy), original = try await MediaTools.probe(video)
        XCTAssertTrue(info.hasVideo && info.hasAudio)
        XCTAssertEqual(info.duration, original.duration, accuracy: 0.3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("copy.part.mp4").path))

        let clip = folder.appendingPathComponent("clip.mp4")
        try await Converter.clip(video, start: 3, end: 6, fps: 4, sound: false, to: clip) { _ in }
        let part = try await MediaTools.probe(clip)
        XCTAssertEqual(part.duration, 3, accuracy: 0.3)
        XCTAssertFalse(part.hasAudio)
        let text = try await readText(clip, part.duration)
        XCTAssertTrue(text.map(\.text).contains("Beta"), "the right part: \(text)")

        let webm = folder.appendingPathComponent("w.webm")
        try Fixtures.webm.write(to: webm)
        let encoded = try await MediaTools.probe(MediaTools.convert(webm, to: folder, name: "w"))
        XCTAssertTrue(encoded.hasVideo)
        XCTAssertEqual(encoded.duration, 2, accuracy: 0.6)

        let broken = folder.appendingPathComponent("b.webm")
        try Data("not a video".utf8).write(to: broken)
        do { _ = try await MediaTools.convert(broken, to: folder, name: "b"); XCTFail() } catch { XCTAssertEqual(error.localizedDescription, MediaError.unreadable.localizedDescription) }
    }

    func testStoppingCancelsTheJob() async throws {
        answer(polls: 1_000_000)
        let library = try Library(root: folder.appendingPathComponent("lib"))
        let processor = Processor(library: library, settings: settings(key: "test-key")) { _ in FakeGemini.client() }
        processor.notifies = false
        let id = library.add(try await makeVideo(), mode: .notesOnly, folder: nil)
        processor.kick()
        try await wait { (try? library.db.checkpoint(id).pendingJob) ?? nil != nil }
        processor.stop([id])
        try await wait { processor.activity == nil }
        XCTAssertEqual(library.item(id)?.status, .stopped)
        XCTAssertNil(try library.db.checkpoint(id).pendingJob)
        try await wait(5) { FakeGemini.log.contains("POST /v1beta/interactions/n1/cancel") }
    }

    func testARejectedKeyIsReported() async throws {
        FakeGemini.handler = { _, _ in (400, [:], ["error": ["message": "API key not valid"]]) }
        let library = try Library(root: folder.appendingPathComponent("lib"))
        let processor = Processor(library: library, settings: settings(key: "test-key")) { _ in FakeGemini.client() }
        processor.notifies = false
        let id = library.add(try await makeVideo(), mode: .both, folder: nil)
        processor.kick()
        try await wait { library.item(id)!.status == .failed }
        XCTAssertEqual(library.item(id)?.error, AIError(kind: .invalidKey).errorDescription)
    }

    /// Left alone, macOS stores 用 as ⽤ and drops commas, so nothing could be found or copied.
    func testTextInAPDFCanBeFoundAndCopied() throws {
        let library = try Library(root: folder.appendingPathComponent("lib"))
        let file = folder.appendingPathComponent("a.mp4")
        try Data([0]).write(to: file)
        let item = library.item(library.add(file, mode: .both, folder: nil))!
        let words = "西班牙，民主、独立，用长风马鸟；《宣言》“好”（年）！"
        let items = ["1", "2", "3"].map { Diagram.Item(id: $0, parent: "", label: "甲" + words, detail: "乙" + words, mark: "1803年", time: nil) }
        var tree = items
        (tree[1].parent, tree[2].parent) = ("1", "1")
        let body = "丙\(words)**丁\(words)**完\n\n| 年份 | 说明 |\n|---|---|\n| 1803 | 戊\(words) |\n\n> **己**：\(words)\n\n> [!庚\(words)] 辛\(words)\n\n- 壬\(words)"
        let note = Note(overview: "癸" + words, highlights: [], actions: [], sections: (1...9).map { NoteSection(start: Double($0), title: "第\($0)段" + words, body: body) },
                        diagrams: [Diagram(kind: .timeline, title: "图", items: items), Diagram(kind: .flow, title: "图", items: tree), Diagram(kind: .mindmap, title: "图", items: tree)])
        let pdf = try XCTUnwrap(PDFDocument(data: Exporter.pdf(item, note, [:], library)))
        let text = (0..<pdf.pageCount).compactMap { pdf.page(at: $0)?.string }.joined()
        XCTAssertEqual(text.unicodeScalars.filter { (0x2E80...0x2FDF).contains($0.value) }.count, 0, text)
        let plain = text.precomposedStringWithCompatibilityMapping.filter { !$0.isWhitespace }
        for mark in ["甲", "乙", "丙", "丁", "戊", "辛", "壬", "癸"] { XCTAssertTrue(plain.contains(mark + "西班牙,民主、独立,用长风马鸟;《宣言》“好”(年)!"), mark + "\n" + plain) }
        XCTAssertFalse(pdf.findString("民主", withOptions: []).isEmpty)
        XCTAssertEqual(pdf.outlineRoot?.numberOfChildren, 9)
        XCTAssertGreaterThan(pdf.pageCount, 1)
        XCTAssertTrue(plain.contains("2"), "page numbers")
    }

    func testImportSkipsDuplicatesAndOtherFiles() throws {
        let library = try Library(root: folder.appendingPathComponent("lib"))
        let media = folder.appendingPathComponent("m")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        for name in ["2.mp4", "10.mp4", "a.webm", "note.txt", "x.mp3"] { try Data([0]).write(to: media.appendingPathComponent(name)) }
        XCTAssertEqual(library.newMedia(in: [media, media.appendingPathComponent("2.mp4")]).map(\.lastPathComponent), ["2.mp4", "10.mp4", "a.webm", "x.mp3"])
        library.add(library.newMedia(in: [media])[0], mode: .both, folder: nil)
        XCTAssertEqual(library.newMedia(in: [media]).count, 3)
    }

    func testLoadsWebsiteResultFiles() throws {
        let library = try Library(root: folder.appendingPathComponent("lib"))
        let file = folder.appendingPathComponent("demo.ovtest.json")
        try Data(#"{"name":"Demo","summary":"Intro\n## One\nBody","transcript":[{"timestamp":"00:03","speaker":"A","text":"Hi"}]}"#.utf8).write(to: file)
        XCTAssertEqual(ResultsFile.load(file, into: library), 1)
        let item = library.items[0]
        XCTAssertEqual(try library.db.note(item.id)?.sections.map(\.title), ["One"])
        XCTAssertEqual(try library.db.lines(item.id).first?.start, 3)
    }
}
