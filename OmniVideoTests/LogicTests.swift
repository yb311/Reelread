import XCTest
@testable import OmniVideo

final class LogicTests: XCTestCase {
    override func setUp() { Localizer.language = .zh }

    func testTimecodes() {
        XCTAssertEqual(Timecode.parse("1:02:03"), 3723)
        XCTAssertEqual(Timecode.parse("[02:03.5]"), 123.5)
        XCTAssertEqual(Timecode.parse("00:01,250"), 1.25)
        XCTAssertNil(Timecode.parse("abc"))
        XCTAssertNil(Timecode.parse(""))
        XCTAssertEqual(Timecode.string(3723), "1:02:03")
        XCTAssertEqual(Timecode.subtitle(3723.0456, separator: ","), "01:02:03,046")
        XCTAssertEqual(Timecode.subtitle(59.9996, separator: "."), "00:01:00.000")
    }

    private func line(_ start: Double, _ text: String, _ speaker: String = "A") -> TranscriptLine {
        TranscriptLine(id: "\(start)", start: start, end: 0, speaker: speaker, text: text)
    }

    func testSubtitleTimingAndLookup() {
        let lines = Subtitles.withEndTimes([line(10, "world"), line(2, "hello"), line(4, "there")], duration: 60)
        XCTAssertEqual(lines.map(\.start), [2, 4, 10])
        XCTAssertLessThanOrEqual(lines[0].end, 4)
        XCTAssertLessThan(lines[1].end, 10, "does not linger through silence")
        XCTAssertGreaterThan(lines[2].end, 10)
        XCTAssertEqual(Subtitles.line(at: 2.5, in: lines)?.text, "hello")
        XCTAssertNil(Subtitles.line(at: 9, in: lines))
        XCTAssertNil(Subtitles.line(at: 0, in: lines))
    }

    func testSubtitleExport() {
        let lines = Subtitles.withEndTimes([line(0, "a < b", "甲"), line(1, "好", "乙")], duration: 5)
        let srt = Subtitles.export(lines, as: .srt, speakers: true)
        XCTAssertTrue(srt.hasPrefix("1\n00:00:00,000 --> 00:00:01,000\n甲: a < b\n\n2\n"), srt)
        XCTAssertFalse(Subtitles.export(lines, as: .srt, speakers: false).contains("甲"))
        XCTAssertTrue(Subtitles.export(lines, as: .vtt, speakers: false).hasPrefix("WEBVTT\n\n00:00:00.000 --> 00:00:01.000\na &lt; b"))
    }

    // MARK: Scenes

    /// A picture where the first `filled` of 100 cells are dark.
    private func picture(_ filled: Int, base: UInt8 = 240) -> [UInt8] { (0..<100).map { $0 < filled ? 20 : base } }

    func testKeepsTheFullestStateOfASlide() {
        // A slide that gains one bullet, then a different slide.
        let samples = [5, 5, 5, 8, 8, 8, 60, 60, 60].enumerated().map { SceneDetector.Sample(time: Double($0), luma: picture($1)) }
        let picks = SceneDetector.pick(samples, limit: 10)
        XCTAssertEqual(picks.map(\.time), [5, 8])
    }

    func testSkipsBlankAndRepeatedPictures() {
        let blank = [UInt8](repeating: 0, count: 100)
        let samples = [picture(10), picture(10), blank, blank, picture(70), picture(70), picture(10), picture(10)]
            .enumerated().map { SceneDetector.Sample(time: Double($0), luma: $1) }
        XCTAssertEqual(SceneDetector.pick(samples, limit: 10).map(\.time), [1, 5])
    }

    func testSeparatesTextSlidesOnTheSameBackground() {
        // Three slides whose text covers 3% of the picture, in different places.
        func slide(_ range: Range<Int>) -> [UInt8] { (0..<1000).map { range.contains($0) ? 20 : 240 } }
        let slides = [slide(0..<30), slide(100..<130), slide(200..<230)]
        let samples = slides.flatMap { [$0, $0, $0] }.enumerated().map { SceneDetector.Sample(time: Double($0), luma: $1) }
        XCTAssertEqual(SceneDetector.pick(samples, limit: 10).map(\.time), [2, 5, 8])
    }

    func testLimitDropsTheShortestScenes() {
        let samples = [10, 10, 10, 10, 60, 90, 90, 90].enumerated().map { SceneDetector.Sample(time: Double($0), luma: picture($1)) }
        XCTAssertEqual(SceneDetector.pick(samples, limit: 2).map(\.time), [3, 7])
        XCTAssertTrue(SceneDetector.pick([], limit: 5).isEmpty)
    }

    func testFindsTheStillOnScreen() {
        // Stills are taken at the end of their scene.
        let frames = [10.0, 23, 49].map { Frame(id: "\($0)", time: $0, file: "") }
        XCTAssertEqual([0, 9, 11, 23.2, 24, 50].map { frames.showing(at: $0)?.time }, [10, 10, 23, 23, 49, 49])
        XCTAssertNil([Frame]().showing(at: 1))
    }

    // MARK: Model output

    func testTranscriptParsingWithOffset() throws {
        let raw = #"[{"start":"00:05.5","speaker":"Ann","text":"Hi"},{"start":"99:00","speaker":"","text":"late"},{"start":"0:01","speaker":"x","text":"  "}]"#
        let lines = try XCTUnwrap(ModelOutput.transcript(raw, offset: 100, end: 200))
        XCTAssertEqual(lines.map(\.start), [105.5, 200])
        XCTAssertEqual(lines[1].speaker, "Speaker 1")
        XCTAssertNil(ModelOutput.transcript("sorry", offset: 0, end: 1))
    }

    func testRepairsCutOffJSON() throws {
        let cut = "```json\n" + #"[{"start":"0:01","speaker":"A","text":"brace } and \" quote"},{"start":"0:02","speaker":"A","te"#
        XCTAssertEqual(ModelOutput.transcript(cut, offset: 0, end: 9)?.count, 1)
    }

    func testNoteParsing() throws {
        let frame = Frame(id: "v/1", time: 3, file: "1.jpg")
        let raw = #"{"kind":"tutorial","overview":"O","tags":["a"],"cover":"F1","highlights":[{"text":"h","time":""}],"actions":[],"sections":[{"start":"00:00:09","title":"Two","body":"b","frames":["F1","F9"],"snippets":[{"kind":"formula","detail":"x^2","text":"x²"}]},{"start":"0:01","title":"One","body":"","frames":["F1"],"snippets":[]}]}"#
        let parsed = try XCTUnwrap(ModelOutput.note(raw, frames: ["F1": frame], duration: 8))
        XCTAssertEqual(parsed.kind, .tutorial)
        XCTAssertEqual(parsed.cover, "v/1")
        XCTAssertEqual(parsed.note.sections.map(\.title), ["One", "Two"])
        XCTAssertEqual(parsed.note.sections[1].start, 8, "clamped to the video")
        XCTAssertEqual(parsed.note.sections.flatMap(\.frameIDs), ["v/1"], "unknown and repeated stills are dropped")
        XCTAssertNil(parsed.note.highlights[0].time)
        XCTAssertNil(ModelOutput.note("{}", frames: [:], duration: 8))
    }

    // MARK: Text

    func testMarkdownBlocks() {
        XCTAssertEqual(MarkdownText.blocks("one\ntwo\n\n- a\n2. b\n### h\n> q\n```\nx\n\ny\n```"), [
            .paragraph("one\ntwo"), .bullet("•", "a"), .bullet("2.", "b"), .heading("h", 3), .quote("q"), .code("x\n\ny")])
    }

    func testCitationsBecomeLinks() {
        let id = UUID().uuidString
        XCTAssertEqual(AssistantView.linked("See [1:05].", title: { _ in nil }), "See [1:05](omni://seek?t=65).")
        XCTAssertEqual(AssistantView.linked("[\(id) 01:00:00]", title: { _ in "Talk [1]" }), "[Talk (1) 01:00:00](omni://seek?id=\(id)&t=3600)")
        XCTAssertEqual(AssistantView.linked("[1:05](http://x)", title: { _ in nil }), "[1:05](http://x)")
        XCTAssertEqual(AssistantView.linked("[note]", title: { _ in nil }), "[note]")
    }

    func testCitationsAreResolvedForTwoDigitNumbers() {
        let items = (1...11).map { MediaItem(id: "id\($0)", title: "", path: "") }
        XCTAssertEqual(Assistant.resolveCitations("[V1 0:01] [V11 0:02]", items), "[id1 0:01] [id11 0:02]")
    }

    func testJoiningText() {
        XCTAssertEqual(VideoDocument.join(["你好", "世界"]), "你好世界")
        XCTAssertEqual(VideoDocument.join(["Hello", "world"]), "Hello world")
    }

    // MARK: Long subtitles

    func testLongLinesAreSplitAtNaturalPlaces() {
        let text = "The colonists were not happy about the taxes, and they threw the tea into the harbour because nobody had asked them first."
        let parts = Subtitles.split([TranscriptLine(id: "a", start: 10, end: 18, speaker: "A", text: text)])
        XCTAssertEqual(parts.map(\.text), ["The colonists were not happy about the taxes,", "and they threw the tea into the harbour because nobody had asked them first."])
        XCTAssertEqual(parts[0].id, "a")
        XCTAssertEqual(parts[0].start, 10)
        XCTAssertEqual(parts[0].end, parts[1].start)
        XCTAssertEqual(parts[1].end, 18)
        XCTAssertEqual(parts[1].start, 13, accuracy: 0.4)
        XCTAssertEqual(Subtitles.split(parts), parts, "splitting again changes nothing")

        let chinese = "贝叶斯定理回答的问题是我们看到新的证据以后应该怎样更新原来的判断，而不是直接相信眼前的检测结果就是最后的真相，这一点经常被人忽略"
        let lines = Subtitles.split([TranscriptLine(start: 0, end: 9, speaker: "A", text: chinese)])
        XCTAssertEqual(lines.map(\.text).joined(), chinese)
        XCTAssertTrue(lines.count > 1 && lines.allSatisfy { $0.text.count <= 42 }, "\(lines.map(\.text))")

        let whole = TranscriptLine(start: 0, end: 5, speaker: "A", text: String(repeating: "x", count: 200))
        XCTAssertEqual(Subtitles.split([whole]), [whole], "there is nowhere to break it")
    }

    func testBilingualExport() {
        let lines = [TranscriptLine(start: 0, end: 1, speaker: "A", text: "Hello", translation: "你好"), TranscriptLine(start: 1, end: 2, speaker: "A", text: "Bye")]
        XCTAssertTrue(Subtitles.export(lines, as: .srt, speakers: true, content: .both).contains("00:00:01,000\nHello\n你好\n"))
        let translated = Subtitles.export(lines, as: .vtt, speakers: true, content: .translated)
        XCTAssertTrue(translated.contains("你好") && translated.contains("Bye") && !translated.contains("Hello"))
    }

    func testKnowsWhenNoTranslationIsNeeded() {
        XCTAssertTrue(Processor.isWritten("今天我们来讲贝叶斯定理，它回答一个问题", in: "zh-Hans-CN"))
        XCTAssertFalse(Processor.isWritten("Today we talk about the history of the United States", in: "zh"))
        XCTAssertTrue(Processor.isWritten("Today we talk about the history of the United States", in: "en-GB"))
    }

    // MARK: Diagrams

    func testDiagramsAreRepairedOrDropped() throws {
        func parse(_ json: String) -> Diagram? { ModelOutput.diagram(ModelOutput.json(json), duration: 100) }
        let map = try XCTUnwrap(parse(#"{"kind":"mindmap","title":"T","items":[{"id":"a","parent":"","label":"Root"},{"id":"b","parent":"zzz","label":"Lost"},{"id":"c","parent":"d","label":"Loop"},{"id":"d","parent":"c","label":"Leaf","time":"0:05"}]}"#))
        XCTAssertEqual(map.roots.map(\.label), ["Root"])
        XCTAssertEqual(map.children(of: "a").map(\.label), ["Lost", "Loop"])
        XCTAssertEqual(map.children(of: "c").first?.time, 5)
        XCTAssertNil(parse(#"{"kind":"bars","items":[{"id":"1","label":"A","mark":"many"},{"id":"2","label":"B","mark":"3"}]}"#), "no amount to draw")
        XCTAssertNil(parse(#"{"kind":"mindmap","title":"","items":[]}"#))
        XCTAssertEqual(parse(#"{"kind":"comparison","columns":["","A","B"],"rows":[["x","1"],["",""]]}"#)?.rows, [["x", "1", ""]])
    }

    func testAmountsAsWritten() {
        for (text, value) in [("18%", 18), ("1,200", 1200), ("$7 million", 7e6), ("3.5万", 35000), ("2 亿美元", 2e8), ("about 40 people", 40), ("1803", 1803)] as [(String, Double)] {
            XCTAssertEqual(Diagram.number(text), value, text)
        }
        XCTAssertNil(Diagram.number("many"))
    }

    // MARK: Notes as a document

    private static let frames = ["t1", "t2", "t3"].enumerated().map { Frame(id: "v/\($1)", time: Double($0), file: "\($1).jpg") }
    private let tree = NoteTree(itemID: "v", frames: frames)

    /// Read back as if everything had been changed, so that nothing is taken from the old notes.
    private func again(_ note: Note) throws -> Note {
        let data = try JSONEncoder().encode(tree.tree(note))
        var empty = note
        (empty.overview, empty.highlights, empty.actions, empty.sections, empty.diagrams) = ("", [], [], [], nil)
        return tree.note(try JSONDecoder().decode(Tree.self, from: data), before: empty)
    }

    func testNotesGoToTheEditorAndBack() throws {
        let flow = Diagram(kind: .flow, title: "F", items: [
            .init(id: "x", label: "Check", time: 3), .init(id: "y", parent: "x", label: "Go", detail: "now", mark: "yes"), .init(id: "z", parent: "x", label: "Stop", mark: "no")])
        XCTAssertTrue(flow.markdown.contains(#"n1 -->|"yes"| n2"#))
        let table = Diagram(kind: .comparison, title: "", columns: ["", "A"], rows: [["x", "1"]])
        XCTAssertTrue(table.markdown.contains("| x | 1 |"))
        let bars = Diagram(kind: .bars, title: "B", items: [.init(id: "1", label: "a", mark: "3.5万"), .init(id: "2", label: "b", mark: "2")])
        let snippet = Snippet(kind: .code, detail: "swift", text: "let a = 1\n\n  b()")
        let body = "## Lead\n\nOne **b** [l](https://a.b)\ntwo\n\n- a\n- *b*\n\n3. x\n4. y\n\n1. new\n\n> q\n> r\n\n> [!Tip] s\n> t\n\n```\n  code\n\nmore\n```\n\n| a | b |\n| --- | --- |\n| 1 |  |\n\n![T | c](t1 side)\n\nbeside\n\n![](t2)\n![x](t3)\n\n![](\(flow.ref))\n\n![](\(snippet.ref))\n\n![](\(table.ref))"
        let note = Note(overview: "o\n\n- p", highlights: [.init(text: "h **b**", time: 4)], actions: [.init(text: "do *it*", owner: "A", done: true)],
                        sections: [NoteSection(start: 5, title: "S", body: body, frameIDs: ["v/t1", "v/t2", "v/t3"], snippets: [snippet], diagrams: [flow, table]), NoteSection(start: 9, title: "", body: "")], diagrams: [bars])
        XCTAssertEqual(try again(note), note)
    }

    func testOnlyWhatWasEditedIsWrittenAgain() throws {
        // By an earlier version: written differently, and without places for pictures.
        let odd = NoteSection(start: 0, title: "t", body: "* a\n\n* b\nc", frameIDs: ["v/t1", "v/t2", "v/t3", "v/gone"])
        let note = Note(overview: "x\n\n\ny", highlights: [], actions: [], sections: [odd, NoteSection(start: 1, title: "u", body: "z")])
        var doc = tree.tree(note)
        XCTAssertEqual(doc.children[4].children.map(\.type), ["stitle", "still", "row", "item", "item", "paragraph"])
        XCTAssertEqual(tree.note(doc, before: note), note)
        doc.content![5].content![1] = Tree("paragraph", nil, Tree.plain("new"))
        var expected = note
        expected.sections[1].body = "new"
        XCTAssertEqual(tree.note(doc, before: note), expected)
        doc.content![4].content!.removeLast()
        XCTAssertEqual(tree.note(doc, before: note).sections[0].body, "![](t1)\n\n![](t2)\n![](t3)\n\n- a\n- b")
    }

    func testWhatIsTypedIsMeantLiterally() {
        for text in ["- a", "1. a", "# a", "> a", "| a | b |", "```", "![a](b)", "* a * b", "• a", "**", "a\n- b", "2 ** 3", "\\- a", "[a](b)"] {
            let nodes = text.components(separatedBy: "\n").enumerated().flatMap { ($0 > 0 ? [Tree("br")] : []) + Tree.plain($1) }
            let source = NoteTree.text([Tree("paragraph", nil, nodes)]).source
            let read = tree.blocks(source, of: nil)
            XCTAssertEqual(read.map(\.type), ["paragraph"], text)
            XCTAssertEqual(read.first?.words.replacingOccurrences(of: "\u{00A0}", with: " "), text)
        }
    }

    func testUnfinishedPartsAreWrittenSensibly() {
        func item(_ text: String, _ n: Double) -> Tree { Tree("item", ["numbered": .bool(true), "n": .number(n)], Tree.plain(text)) }
        XCTAssertEqual(NoteTree.text([item("b", 2), item("", 5), item("a", 1), Tree("paragraph"), Tree("paragraph", nil, Tree.plain("p")), Tree("quote", nil, [Tree("paragraph")])]).source, "1. b\n2. a\n\np", "numbers count on, what is empty is left out")
        // Items without a name or an id yet.
        func node(_ label: String, _ below: [Tree] = [], id: Tree.Value = .null) -> Tree {
            Tree("ditem", ["id": id], [Tree("dmark"), Tree("dbox", nil, [Tree("dlabel", nil, Tree.plain(label)), Tree("ddetail")])] + (below.isEmpty ? [] : [Tree("dchildren", nil, below)]))
        }
        let diagram = NoteTree.diagram(Tree("diagram", ["id": .string("d"), "kind": .string("mindmap")], [Tree("dtitle"), node("root", [node("a", id: .string("1")), node(""), node("b", id: .string("1"))], id: .string("2"))]))
        XCTAssertEqual(diagram?.items.map(\.label), ["root", "a", "b"])
        XCTAssertEqual(Set(diagram?.items.map(\.id) ?? []).count, 3)
        XCTAssertEqual(diagram?.children(of: "2").map(\.label), ["a", "b"])
    }

    func testNotesFromEarlierVersionsStillOpen() throws {
        let old = #"{"overview":"o","highlights":[],"actions":[],"sections":[{"id":"1","start":0,"title":"t","body":"b","frameIDs":[],"snippets":[]}]}"#
        XCTAssertEqual(try JSONDecoder().decode(Note.self, from: Data(old.utf8)).sections.count, 1)
        let checkpoint = #"{"framesDone":true,"transcribedUntil":12,"transcriptDone":true,"notesDone":true}"#
        XCTAssertTrue(try JSONDecoder().decode(Checkpoint.self, from: Data(checkpoint.utf8)).notesDone)
    }

    // MARK: Text in the picture

    private func read(_ pictures: [[(String, Float)]?]) -> [ScreenLine] {
        ScreenReader.lines(pictures.enumerated().map { n, lines in
            (Double(n) * 0.5, lines.map { $0.enumerated().map { ScreenReader.Found(text: $1.0, confidence: $1.1, place: Double($0)) } })
        }, step: 0.5, duration: 100)
    }

    func testTextIsFollowedThroughThePictures() {
        let lines = read([[("1585", 1)], [("1585", 1), ("Roan", 0.5)], [("1585", 1), ("Roanoake", 1)], nil, nil, [("1607", 1)], [("1607", 1)]])
        XCTAssertEqual(lines.map(\.text), ["1585", "Roanoake", "1607"], "growing text is one line, a new number is a new one")
        XCTAssertEqual(lines[1].start, 0.25)
        XCTAssertEqual(lines[1].end, 2.25, "it stays while the picture does not change")
        XCTAssertEqual(lines.showing(at: 1.5).map(\.text), ["1585", "Roanoake"])
        XCTAssertEqual(lines.showing(at: 2.6).map(\.text), ["1607"])
    }

    func testScrapsAreLeftOutAndMissesBridged() {
        let lines = read([[("British Colonies", 1)], [("Britsh Colonies", 0.5)], [], [("British Colonies", 1)], [("sh Colonies", 1)], [("i !x", 0.3)], [], [], [("Thank you", 1)]])
        XCTAssertEqual(lines.map(\.text), ["British Colonies", "Thank you"])
        XCTAssertEqual(lines[0].end, 1.75)
    }

    func testTheAIGetsEachLineOnceAndNoBurnedInSubtitles() {
        let screen = [ScreenLine(start: 1, end: 3, place: 0, text: "1776"), ScreenLine(start: 5, end: 6, place: 0, text: "1776"), ScreenLine(start: 5, end: 7, place: 1, text: "we need help")]
        let speech = [TranscriptLine(start: 5, end: 7, speaker: "A", text: "Oh, we need help!")]
        XCTAssertEqual(screen.listed(besides: speech, limit: 1000), "[0:01-0:03] 1776\n")
    }

    func testTimesWrittenWithTheWrongUnits() {
        XCTAssertEqual(Timecode.parse("03:47:00", within: 764), 227)
        XCTAssertEqual(Timecode.parse("00:03:47", within: 764), 227)
        XCTAssertEqual(Timecode.parse("1:03:47", within: 7200), 3827)
        XCTAssertNil(Timecode.parse("99:00", within: 764))
        let frames = ["F1": Frame(id: "1", time: 40, file: ""), "F2": Frame(id: "2", time: 90, file: "")]
        let raw = #"{"overview":"o","sections":[{"start":"0:00","title":"A"},{"start":"99:00","title":"B","frames":["F2"]},{"start":"03:47:00","title":"C"}]}"#
        XCTAssertEqual(ModelOutput.note(raw, frames: frames, duration: 764)?.note.sections.map(\.start), [0, 40, 227])
    }

    func testHowCloselyThePlanLooks() {
        XCTAssertEqual(WatchPlan(0...60, hasSpeech: true).fps, 4)
        XCTAssertEqual(WatchPlan(0...764, hasSpeech: true).fps, 1)
        XCTAssertEqual(WatchPlan(0...764, hasSpeech: true).tokens, 53_480)
        XCTAssertNil(WatchPlan(0...7200, hasSpeech: true).fps, "long videos are left to the model")
        XCTAssertTrue(WatchPlan(0...60, hasSpeech: false).hasSound)
    }

    // MARK: Long recordings

    func testLongRecordingsAreDividedAtPauses() {
        XCTAssertEqual(PartPlan.end(from: 0, to: 5400, lines: []), 5400, "up to an hour and a half stays in one piece")
        XCTAssertEqual(PartPlan.count(from: 0, to: 36000), 10)
        let lines = [TranscriptLine(start: 3500, end: 3590, speaker: "A", text: "a"), TranscriptLine(start: 3620, end: 3625, speaker: "A", text: "b"), TranscriptLine(start: 3626, end: 3630, speaker: "A", text: "c")]
        XCTAssertEqual(PartPlan.end(from: 0, to: 7200, lines: lines), 3620)
        var start = 0.0, parts = 0
        while start < 100_000 {
            let end = PartPlan.end(from: start, to: 100_000, lines: [])
            XCTAssertLessThanOrEqual(end - start, 5400)
            (start, parts) = (end, parts + 1)
        }
        XCTAssertEqual(parts, 28)
    }

    func testListingHoursOfTextIsFast() {
        let speech = (0..<20_000).map { TranscriptLine(start: Double($0) * 2, end: Double($0) * 2 + 2, speaker: "A", text: "spoken words number \($0)") }
        let screen = (0..<20_000).map { ScreenLine(start: Double($0) * 2, end: Double($0) * 2 + 1, place: 0, text: $0 % 2 == 0 ? "words number \($0)" : "a slide about \($0)") }
        let begin = Date(), text = screen.listed(besides: speech, limit: .max)
        XCTAssertEqual(text.split(separator: "\n").count, 10_000)
        XCTAssertLessThan(Date().timeIntervalSince(begin), 10)
        XCTAssertTrue([ScreenLine(start: 3700, end: 3710, place: 0, text: "x")].listed(besides: [], limit: 100, offset: 3600) == "[1:40-1:50] x\n")
    }

    // MARK: Choosing stills

    private func candidate(_ time: Double, _ look: [Float], text: String = "", pointed: Bool = false, person: Bool = false) -> StillSelector.Candidate {
        .init(frame: Frame(id: "\(time)", time: time, file: ""), hold: 10, newText: text, isPointedAt: pointed, isPerson: person, look: look)
    }

    func testValuableStillsAreChosenFirst() {
        let all = [candidate(10, [1, 0, 0], person: true), candidate(20, [0, 1, 0], text: "Revenue by region, 2024 to 2026"), candidate(30, [0.99, 0.05, 0], person: true),
                   candidate(40, [0, 0, 1], pointed: true), candidate(50, [0, 1, 0], text: "Costs by region, 2024 to 2026")]
        XCTAssertEqual(StillSelector.best(all, limit: 3).map(\.frame.time), [20, 40, 50], "slides that look alike count if their text is new")
        XCTAssertEqual(StillSelector.best(all, limit: 10).map(\.frame.time).filter { [10, 30].contains($0) }.count, 1, "one view of the speaker is enough")
        XCTAssertTrue(StillSelector.best([], limit: 3).isEmpty)
    }

    func testOnlyNewTextThatIsNotReadOutCounts() {
        let frames = [Frame(id: "1", time: 10, file: "none"), Frame(id: "2", time: 20, file: "none")]
        let screen = [ScreenLine(start: 0, end: 30, place: 0, text: "Channel logo"), ScreenLine(start: 12, end: 30, place: 1, text: "we need help"), ScreenLine(start: 12, end: 30, place: 2, text: "42 percent")]
        let speech = [TranscriptLine(start: 13, end: 16, speaker: "A", text: "We need help."), TranscriptLine(start: 17, end: 19, speaker: "A", text: "As you can see, it fell.")]
        let found = StillSelector.candidates(frames, screen: screen, speech: speech, directory: URL(fileURLWithPath: "/nowhere"), from: 0)
        XCTAssertEqual(found.map(\.newText), ["Channel logo", "42 percent"])
        XCTAssertEqual(found.map(\.isPointedAt), [false, true])
    }

    func testReadingWhichStillsWerePicked() throws {
        let raw = #"{"picks":[{"id":"C3","detail":true},{"id":"C1","detail":false},{"id":"C3","detail":false},{"id":"C99","detail":true}],"other":1}"#
        let answer = try XCTUnwrap(ModelOutput.stills(raw, count: 5))
        XCTAssertEqual(answer.map(\.index), [2, 0])
        XCTAssertEqual(answer.map(\.isDetailed), [true, false])
        XCTAssertNil(ModelOutput.stills("no", count: 5))
    }

    func testALongTakeGetsMoreThanOneStill() {
        // The picture keeps moving and slowly becomes something else, without a cut.
        let samples = (0..<200).map { t in SceneDetector.Sample(time: Double(t), luma: (0..<400).map { UInt8(($0 + t * 2) % 400 < 200 ? 200 : 30) }) }
        XCTAssertGreaterThan(SceneDetector.pick(samples, limit: 50).count, 3)
    }

    func testEveryTextIsOnAStillAndNoStillIsWasted() {
        // To the detector, all these pictures are the same.
        let samples = (0..<100).map { SceneDetector.Sample(time: Double($0), luma: picture(10)) }
        func line(_ start: Double, _ end: Double, _ text: String, place: Double = 50) -> ScreenLine { ScreenLine(start: start, end: end, place: place, text: text) }
        let slide = [line(0, 40, "Three reasons"), line(5, 40, "It is cheap"), line(15, 40, "It is fast"), line(30, 40, "It is quiet")]
        let text = SceneDetector.meaningful(slide + [line(40, 60, "Where to buy it"), line(70, 80, "It is fast"), line(70, 71, "Blink"), line(62, 66, "spoken along", place: 250)],
                                            speech: [TranscriptLine(start: 62, end: 66, speaker: "A", text: "Spoken along!")], duration: 100)
        XCTAssertEqual(text.map(\.text), ["Three reasons", "It is cheap", "It is fast", "It is quiet", "Where to buy it"])
        let times = SceneDetector.pick(samples, text: text, limit: 50).map(\.time)
        XCTAssertTrue(times.contains { (30...40).contains($0) }, "the slide when it is complete")
        for line in text { XCTAssertTrue(times.contains { $0 >= line.start && $0 <= line.end }, line.text) }
        XCTAssertLessThanOrEqual(times.count, 3, "not one still for every line: \(times)")
        XCTAssertTrue(SceneDetector.pick(samples, cues: [50...56], limit: 50).contains { (50...56).contains($0.time) }, "what the speaker points at")
    }

    func testBurnedInSubtitlesNeedNoTranscriptToBeRecognized() {
        let subtitles = (0..<30).map { ScreenLine(start: Double($0) * 3, end: Double($0) * 3 + 3, place: 260, text: "words of line number \($0)") }
        XCTAssertEqual(SceneDetector.meaningful(subtitles + [ScreenLine(start: 5, end: 60, place: 20, text: "Chapter one")], speech: [], duration: 90).map(\.text), ["Chapter one"])
    }

    func testSamplesSurviveAPauseAndStartAfresh() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        func sample(_ time: Double) -> SceneDetector.Sample { .init(time: time, luma: (0..<96 * 54).map { UInt8(($0 + Int(time)) % 251) }) }
        try MediaTools.keep([sample(0.5), sample(1.5)], from: 0, in: folder)
        try MediaTools.keep([sample(1800.5)], from: 1800, in: folder)
        let kept = MediaTools.keptSamples(in: folder)
        XCTAssertEqual(kept.map(\.time), [0.5, 1.5, 1800.5])
        XCTAssertEqual(kept[2].luma, sample(1800.5).luma)
        try MediaTools.keep([sample(3)], from: 0, in: folder)
        XCTAssertEqual(MediaTools.keptSamples(in: folder).map(\.time), [3])
    }

    func testTextStaysCoveredWhenThereAreTooManyStills() {
        // Something new every second, as in a fast animation, and a year now and then.
        let samples = (0..<200).map { (t: Int) -> SceneDetector.Sample in
            let cells = (0..<400).map { (i: Int) -> UInt8 in (i * (t % 7 + 1) + t * 37) % 400 < 200 ? 200 : 30 }
            return SceneDetector.Sample(time: Double(t), luma: cells)
        }
        let text = stride(from: 5.0, to: 190, by: 20).map { ScreenLine(start: $0, end: $0 + 3, place: 20, text: "\(1600 + Int($0))") }
        let times = SceneDetector.pick(samples, text: text, limit: 20).map(\.time)
        XCTAssertEqual(times.count, 20)
        for line in text { XCTAssertTrue(times.contains { $0 >= line.start && $0 <= line.end }, line.text) }
        XCTAssertGreaterThanOrEqual(MediaTools.stillLimit(765), 180)
    }

    func testTextBeingWrittenCountsOnceFinished() {
        let written = [(0.0, "The Ur"), (2.0, "The United States of"), (4.0, "The United States of America")].map { ScreenLine(start: $0.0, end: $0.0 + 2, place: 50, text: $0.1) }
        XCTAssertEqual(SceneDetector.meaningful(written, speech: [], duration: 60).map(\.text), ["The United States of America"])
    }

    func testDiagramsAreChosenByTheContent() {
        let open = Prompts.diagram(nil, existing: [Diagram(kind: .timeline, title: "Expansion")], material: "m", language: "English")
        XCTAssertTrue(open.contains("CHOOSING A DIAGRAM") && open.contains("- timeline: Expansion"))
        XCTAssertFalse(Prompts.diagram(.flow, material: "m", language: "English").contains("CHOOSING A DIAGRAM"))
        // An answer to a question asked by an earlier version.
        let old = #"{"kind":"lecture","overview":"o","mindmap":{"kind":"mindmap","title":"T","items":[{"id":"a","parent":"","label":"R"},{"id":"b","parent":"a","label":"A"},{"id":"c","parent":"a","label":"B"}]},"sections":[]}"#
        XCTAssertEqual(ModelOutput.note(old, frames: [:], duration: 10)?.note.diagrams?.first?.kind, .mindmap)
    }

    // MARK: Free layout

    func testTheModelPlacesPicturesAnywhere() throws {
        let frames = Dictionary(uniqueKeysWithValues: (1...5).map { ("F\($0)", Frame(id: "v/t\($0)00", time: Double($0), file: "\($0).jpg")) })
        let body = #"## Because of gold.\n\nLook ![inline](F1) here:\n- one\n- two\n\n![1803 \| Bought](F2)\n![1819 \| More](F3)\n\n![Map](F4 side)\nBeside it.\n\n![](D1)\n![](S1)\n![again](F2) ![unknown](F9)"#
        let raw = #"{"kind":"lecture","overview":"o","sections":[{"start":"0:01","title":"T","body":""# + body.replacingOccurrences(of: #"\|"#, with: "|")
            + #"","snippets":[{"kind":"code","detail":"","text":"x"}],"diagrams":[{"kind":"timeline","title":"D","items":[{"id":"1","label":"a","mark":"1"},{"id":"2","label":"b","mark":"2"}]}]}]}"#
        let section = try XCTUnwrap(ModelOutput.note(raw, frames: frames, duration: 60)?.note.sections.first)
        XCTAssertEqual(section.frameIDs, ["v/t100", "v/t200", "v/t300", "v/t400"], "each once, unknown ones dropped")
        XCTAssertFalse(section.body.contains("(F1") || section.body.contains("(F9"))
        XCTAssertTrue(section.unplaced.frameIDs.isEmpty && section.unplaced.diagrams.isEmpty && section.unplaced.snippets.isEmpty)
        let blocks = MarkdownText.blocks(section.body)
        XCTAssertEqual(blocks.first, .heading("Because of gold.", 2))
        XCTAssertTrue(blocks.contains(.placed([Placed(ref: "t100", caption: "inline")])), "below the list, not inside the sentence")
        XCTAssertTrue(blocks.contains(.placed([Placed(ref: "t200", caption: "1803 | Bought"), Placed(ref: "t300", caption: "1819 | More")])))
        guard case .side(let picture, let beside)? = NoteRow.rows(section.body, exists: { _ in true }).first(where: { if case .side = $0 { true } else { false } }) else { return XCTFail() }
        XCTAssertEqual(picture.ref, "t400")
        XCTAssertEqual(beside, [.paragraph("Beside it.")])
        XCTAssertFalse(section.plainBody.contains("!["))
        XCTAssertTrue(section.plainBody.contains("1803 | Bought"))
    }

    func testASectionIsOnePointAndOneThingToShow() throws {
        func body(_ main: String, _ show: String, _ then: String = "") throws -> [MarkdownText.Block] {
            let frames = Dictionary(uniqueKeysWithValues: (1...3).map { ("F\($0)", Frame(id: "v/t\($0)", time: Double($0), file: "")) })
            let raw = #"{"above":"diagram","overview":"o","highlights":[{"text":"h","time":""}],"sections":[{"aim":"secret","basis":["secret"],"main":"\#(main)","show":{\#(show)},"start":"0:01","then":"\#(then)","title":"T"}]}"#
            let note = try XCTUnwrap(ModelOutput.note(raw, frames: frames, duration: 60)?.note)
            XCTAssertTrue(note.highlights.isEmpty, "either highlights or a diagram")
            XCTAssertFalse(note.sections[0].body.contains("secret"), "the plan is not shown")
            return MarkdownText.blocks(note.sections[0].body)
        }
        let one = #""pictures":[{"id":"F1","caption":"a [b]"}],"heading":"","text":"""#, picture = Placed(ref: "t1", caption: "a (b)", isSide: true)
        XCTAssertEqual(try body("M.", #""form":"beside","# + one, "E."), [.placed([picture]), .paragraph("M."), .paragraph("E.")])
        XCTAssertEqual(try body("", #""form":"beside","# + one, "E."), [.placed([picture]), .paragraph("E.")])
        XCTAssertEqual(try body("M.", #""form":"large","# + one), [.paragraph("M."), .placed([Placed(ref: "t1", caption: "a (b)")])])
        XCTAssertEqual(try body("", #""form":"row","heading":"","text":"","pictures":[{"id":"F2","caption":""},{"id":"F3","caption":""}]"#, "E."), [.placed([Placed(ref: "t2"), Placed(ref: "t3")]), .paragraph("E.")])
        XCTAssertEqual(try body("M.", #""form":"none","heading":"","text":"","pictures":[]"#), [.paragraph("M.")])
        XCTAssertEqual(try body("M.", #""form":"box","heading":"Tip","text":"Do it.","pictures":[]"#), [.paragraph("M."), .callout("Tip", "Do it.")])
        XCTAssertEqual(try body("M.", #""form":"quote","heading":"","text":"**A** x\n\n**B** y","pictures":[]"#), [.paragraph("M."), .quote("**A** x\n**B** y")])
        XCTAssertEqual(MarkdownText.blocks("![a](t1 side)\n![b](t2)").count, 1, "without text to stand beside, they share a row")
        XCTAssertEqual([120, 780, 3600].map { Prompts.sections($0, .medium) }, [4, 9, 19])

        let whole = #"{"kind":"lecture","sections":[{"start":"0:01","title":"T","main":"M.","show":{"form":"none"}}],"whole":{"above":"highlights","overview":"o","tags":["a"],"highlights":[{"text":"h","time":""}],"diagram":{"kind":"timeline","items":[]}}}"#
        let parsed = try XCTUnwrap(ModelOutput.note(whole, frames: [:], duration: 60))
        XCTAssertEqual([parsed.note.overview, parsed.note.highlights.first?.text, parsed.tags.first], ["o", "h", "a"])
        XCTAssertEqual((Prompts.notesSchema["properties"] as? [String: Any])?.keys.sorted(), ["kind", "sections", "whole"], "the summary is written after the sections")
    }

    func testADiagramIsOnlyShownWhereOneSaysMoreThanWords() throws {
        func note(_ above: String, sections: Bool = true) throws -> Note {
            let section = #"{"start":"0:01","title":"T","main":"M.","show":{"form":"none"}}"#
            return try XCTUnwrap(ModelOutput.note(#"{"kind":"tutorial","sections":[\#(sections ? section : "")],"whole":{"above":"\#(above)","overview":"o","highlights":[{"text":"h","time":""}],"diagram":{"kind":"timeline","title":"D","items":[{"id":"1","label":"a","mark":"1"},{"id":"2","label":"b","mark":"2"}]}}}"#, frames: [:], duration: 60)).note
        }
        for bond in ["course", "causes", "contrast", "amounts"] {
            XCTAssertEqual(try note(bond).diagrams?.count, 1, bond)
            XCTAssertTrue(try note(bond).highlights.isEmpty, bond)
            XCTAssertEqual(try note(bond, sections: false).highlights.count, 1, "long recordings keep their takeaways")
        }
        for bond in ["insights", "parts"] {
            XCTAssertNil(try note(bond).diagrams, bond)
            XCTAssertEqual(try note(bond).highlights.count, 1, bond)
        }
        XCTAssertNil(try note("little").diagrams)
        XCTAssertTrue(try note("little").highlights.isEmpty)
        let kinds = ((Prompts.diagramSchema["properties"] as? [String: Any])?["kind"] as? [String: Any])?["enum"] as? [String]
        XCTAssertEqual(kinds?.contains("mindmap"), false)
        XCTAssertTrue(Prompts.diagram(nil, material: "m", language: "English").contains("mindmap"), "the reader may still ask for one")
    }

    func testLongTextContinuesBelowThePicture() {
        let sentence = "这是一句用来占地方的话，**重点**在这里，一共有三十个字左右吧。"
        let rows = NoteRow.rows("![](t1 side)\n" + String(repeating: sentence, count: 12), exists: { _ in true })
        guard rows.count == 2, case .side(_, let beside) = rows[0], case .paragraph(let first) = beside[0], case .block(.paragraph(let rest)) = rows[1] else { return XCTFail() }
        XCTAssertTrue(first.hasSuffix("。") && rest.hasPrefix("这是"))
        XCTAssertEqual(first + rest, String(repeating: sentence, count: 12))
        XCTAssertNil(NoteRow.split("短。", at: 100))
    }

    func testBoldNextToChinesePunctuation() {
        let text = MarkdownText.inline("签了**《条约》**（Treaty），**甲**和 2 ** 3")
        XCTAssertEqual(String(text.characters), "签了《条约》（Treaty），甲和 2 ** 3")
        XCTAssertEqual(text.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }.map { String(text[$0.range].characters) }, ["《条约》", "甲"])
    }

    func testTablesQuotesAndBoxes() {
        let text = "| a | b |\n|---|:-:|\n| 1 | 2 |\n| 3 |\n\n> **A** hi\n> **B** ho\n\n> [!Result] It was over.\n> Really.\n\n> alone"
        XCTAssertEqual(MarkdownText.blocks(text), [.table([["a", "b"], ["1", "2"], ["3", ""]]), .quote("**A** hi\n**B** ho"), .callout("Result", "It was over.\nReally."), .quote("alone")])
    }

    func testStillsOfEarlierNotesStayAboveTheText() {
        let diagram = Diagram(kind: .timeline, title: "")
        var section = NoteSection(start: 0, title: "", body: "a\n\nb", frameIDs: ["v/t1", "v/t2", "v/t3"], diagrams: [diagram])
        section.place(diagram.ref, at: 2)
        XCTAssertEqual(section.body, "![](t1)\n\n![](t2)\n![](t3)\n\na\n\n![](\(diagram.ref))\n\nb")
    }

    func testAPlaceIsFoundAgainAfterEditing() {
        let place = TextPlace("a\n\nb\n\nc", 2)
        XCTAssertEqual(place.line(in: "a\n\nb\n\nc"), 2)
        XCTAssertEqual(place.line(in: "a\n\nchanged"), 2)
        XCTAssertEqual(place.line(in: "new\n\nchanged\n\nb\n\nc"), 4)
        XCTAssertEqual(place.line(in: "new\n\nb\n\nchanged"), 2)
        XCTAssertEqual(place.line(in: "x"), 1)
    }

    func testBlocksAreWrittenTheWayTheyAreRead() {
        let text = "## Lead\n\nOne\ntwo\n\n- a\n- **b**\n\n1. x\n2. y\n\n> q\n> r\n\n> [!Tip] s\n> t\n\n```\n  code\n\nmore\n```\n\n| a | b |\n| --- | --- |\n| 1 | 2 |\n\n![c](t1 side)"
        for (block, line, end) in MarkdownText.located(text) {
            XCTAssertEqual(MarkdownText.blocks(block.source), [block])
            XCTAssertEqual(text.components(separatedBy: "\n")[line..<end].joined(separator: "\n"), block.source)
        }
        XCTAssertEqual(MarkdownText.blocks(text).source, text)
    }

    func testRichTextGoesToMarkdownAndBack() {
        for text in ["a **b** c", "**a *b* c**", "[x](https://a.b) `c` **[y](https://c.d) z**", "签了**《条约》**（Treaty）", "2 ** 3", "plain", "*i***b**"] {
            let runs = RichText.runs(text), again = RichText.runs(RichText.markdown(runs))
            XCTAssertEqual(again.map(\.text), runs.map(\.text), text)
            XCTAssertEqual(again.map(\.style), runs.map(\.style), text)
        }
        XCTAssertEqual(RichText.markdown([("a ", .init(bold: true)), ("b", .init())]), "**a** b", "no marks next to spaces")
        let literal = RichText.markdown([("a *b* [c](d)", .init())])
        XCTAssertEqual(String(MarkdownText.inline(literal).characters), "a *b* [c](d)")
    }
}
