import AVFoundation
import XCTest
@testable import OmniVideo

/// What the user adds to the notes and does with them, and what happens around them.
@MainActor
final class FeatureTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = Fixtures.folder()
        Localizer.language = .zh
        FakeGemini.log = []
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func wait(_ seconds: Double = 20, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < deadline else { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: Highlighter and comments

    func testMarkedPassagesSurviveTheEditor() throws {
        let tree = NoteTree(itemID: "v", frames: [])
        let texts = ["一段^[重要的话](marker: '')后面", "^[有批注](marker: '为什么%3F')", "^[**粗**体和[链接](https://a.b)](marker: 'x')y", "a ^[b](marker: '1')^[c](marker: '2')", "写着 ^[ 但没有标"]
        for text in texts {
            let note = Note(overview: "", highlights: [], actions: [], sections: [NoteSection(id: "s", start: 0, title: "t", body: text)])
            var empty = note
            empty.sections = []
            let again = tree.note(try JSONDecoder().decode(Tree.self, from: JSONEncoder().encode(tree.tree(note))), before: empty)
            XCTAssertEqual(MarkdownText.inline(again.sections[0].body), MarkdownText.inline(text), text)
            XCTAssertEqual(Marker.passages(again).map(\.comment), Marker.passages(note).map(\.comment), text)
        }
    }

    func testCommentsMayContainAnything() {
        for comment in ["it's (really) 100%", "第一行\n第二行", "](marker: 'x')", "“引号”、🙂 \\ %27"] {
            let text = Marker.written("词", comment)
            XCTAssertFalse(text.contains("\n"))
            XCTAssertEqual(Marker.pieces("前" + text + "后").map(\.comment), [nil, comment, nil])
            XCTAssertEqual(MarkdownText.inline(text).runs[Marker.Key.self].first { _ in true }?.0, comment)
        }
    }

    func testMarksAreFoundButNotShownToTheAIAsCode() throws {
        let body = "先^[看这里](marker: '期末会考')再说"
        XCTAssertEqual(NoteSection(start: 0, title: "", body: body).plainBody, "先看这里（批注：期末会考）再说")
        let library = try Library(root: folder), item = MediaItem(title: "x", path: "/x.mp4")
        library.insert(item)
        try library.db.save(Note(overview: "o", highlights: [], actions: [], sections: [NoteSection(start: 7, title: "t", body: body)]), for: item.id)
        XCTAssertEqual(try library.db.search("期末会考", source: .note).count, 1)
        XCTAssertEqual(try library.db.search("看这里", source: .note).count, 1)
        XCTAssertEqual(try library.db.search("marker", source: .note).count, 0)
        var footnotes: [String] = []
        XCTAssertEqual(Marker.common(body, footnotes: &footnotes), "先==看这里==[^1]再说")
        XCTAssertEqual(footnotes, ["期末会考"])
    }

    // MARK: Stills

    func testATableWithoutContentIsLeftOut() {
        func diagram(_ cell: String) -> Diagram? {
            ModelOutput.note(#"{"whole":{"overview":"x","above":"diagram","diagram":{"kind":"comparison","title":"T","items":[],"columns":["Who","How"],"rows":[["Spain","\#(cell)"]]}},"sections":[]}"#, frames: [:], duration: 10)?.note.diagrams?.first
        }
        XCTAssertNil(diagram(""))
        XCTAssertEqual(diagram("treaties")?.rows, [["Spain", "treaties"]])
    }

    func testArrowsToNeighboursDoNotCoverEachOther() {
        let marks = ModelOutput.annotations(#"{"marks":[{"b_kind":"arrow","box_2d":[660,945,670,953],"e_text":"a"},{"b_kind":"arrow","box_2d":[660,965,670,973],"e_text":"b"}]}"#)
        XCTAssertEqual(marks.count, 2)
        XCTAssertGreaterThan(hypot(marks[0].x - marks[1].x, marks[0].y - marks[1].y), 0.08)
        XCTAssertEqual(marks[1].x + marks[1].w, 0.969, accuracy: 0.02)
        XCTAssertEqual(marks[1].y + marks[1].h, 0.665, accuracy: 0.02)
    }

    func testMarksInAStillAreReadAndKept() throws {
        let marks = ModelOutput.annotations(#"{"marks":[{"a_what":"","b_kind":"box","box_2d":[500,600,100,200],"e_text":"一"},{"a_what":"","b_kind":"arrow","box_2d":[490,90,510,110],"e_text":"二"},{"a_what":"","b_kind":"box","box_2d":[0,0,1000,1200],"e_text":"all"},{"a_what":"","b_kind":"box","box_2d":[5,5],"e_text":"nothing"}]}"#)
        XCTAssertEqual(marks, [StillMark(kind: .box, x: 0.2, y: 0.1, w: 0.4, h: 0.4, text: "一"), StillMark(kind: .arrow, x: 0.268, y: 0.5, w: -0.15, h: 0, text: "二")])
        let tree = NoteTree(itemID: "v", frames: [Frame(id: "v/t1", time: 0, file: "t1.jpg")])
        let note = Note(overview: "", highlights: [], actions: [], sections: [NoteSection(id: "s", start: 0, title: "t", body: "![A | b](t1)", frameIDs: ["v/t1"], marks: ["t1": marks])])
        var empty = note
        empty.sections = []
        XCTAssertEqual(tree.note(try JSONDecoder().decode(Tree.self, from: JSONEncoder().encode(tree.tree(note))), before: empty), note)
    }

    func testMarksAreDrawnWhereTheyBelong() throws {
        let context = CGContext(data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(.white); context.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
        let image = NSBitmapImageRep(cgImage: MarkedStill.draw([StillMark(kind: .box, x: 0.5, y: 0.5, w: 0.25, h: 0.25)], on: context.makeImage()!))
        func isYellow(_ x: Int, _ y: Int) -> Bool { let c = image.colorAt(x: x, y: y)!; return c.redComponent > 0.8 && c.blueComponent < 0.4 }
        XCTAssertTrue(isYellow(260, 100) && isYellow(300, 125), "its upper and right edge")
        XCTAssertFalse(isYellow(250, 125) || isYellow(100, 50))
    }

    // MARK: Word

    func testAWordFileIsComplete() throws {
        let library = try Library(root: folder.appendingPathComponent("lib"))
        var item = MediaItem(title: "课 & <程>", path: "/x.mp4")
        (item.duration, item.kind) = (90, .tutorial)
        library.insert(item)
        let frame = Frame(id: "\(item.id)/t1", time: 3, file: "t1.jpg")
        try FileManager.default.createDirectory(at: library.framesDirectory(item.id), withIntermediateDirectories: true)
        let context = CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        try XCTUnwrap(MediaTools.jpeg(context.makeImage()!, quality: 0.8)).write(to: library.frameURL(frame, of: item.id))
        try library.db.replaceFrames([frame], for: item.id)
        let flow = Diagram(kind: .flow, title: "图", items: [.init(id: "1", label: "甲"), .init(id: "2", parent: "1", label: "乙")])
        let body = "## 小标题\n\n^[重点](marker: '批注内容')和 **粗体** [链接](https://example.com/?a=1&b=2)\n\n- 一\n- 二\n\n1. 甲\n2. 乙\n\n> [!提示] 小心\n\n| a | b |\n| --- | --- |\n| 1 | 2 |\n\n![标题 | 说明](t1)\n\n![](\(flow.ref))"
        let note = Note(overview: "概述", highlights: [.init(text: "要点一", time: 4)], actions: [.init(text: "做事", owner: "张", done: true)],
                        sections: [NoteSection(start: 5, title: "第一节", body: body, frameIDs: [frame.id], diagrams: [flow], marks: ["t1": [StillMark(kind: .box, x: 0.1, y: 0.1, w: 0.3, h: 0.3, text: "看这里")]])])
        let file = folder.appendingPathComponent("a.docx"), out = folder.appendingPathComponent("out")
        try Exporter.word(item, note, [frame.id: frame], library).write(to: file)
        func run(_ tool: String, _ arguments: String...) throws -> String {
            let process = Process(), pipe = Pipe()
            (process.executableURL, process.arguments, process.standardOutput, process.standardError) = (URL(fileURLWithPath: tool), arguments, pipe, pipe)
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, String(decoding: data, as: UTF8.self))
            return String(decoding: data, as: UTF8.self)
        }
        _ = try run("/usr/bin/unzip", "-q", file.path, "-d", out.path)
        for case let part as URL in FileManager.default.enumerator(at: out, includingPropertiesForKeys: nil)! where ["xml", "rels"].contains(part.pathExtension) {
            XCTAssertTrue(XMLParser(data: try Data(contentsOf: part)).parse(), part.lastPathComponent)
        }
        let text = try run("/usr/bin/textutil", "-convert", "txt", "-stdout", file.path)
        for words in ["课 & <程>", "概述", "要点一", "☑  做事（张）", "1. 第一节", "小标题", "重点和 粗体 链接", "提示", "标题", "看这里"] { XCTAssertTrue(text.contains(words), words + "\n" + text) }
        XCTAssertTrue(try String(contentsOf: out.appendingPathComponent("word/comments.xml"), encoding: .utf8).contains("批注内容"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.appendingPathComponent("word/media").path).count, 2)
        XCTAssertGreaterThan(try Exporter.pdf(item, note, [frame.id: frame], library).count, 2000)
    }

    // MARK: Cards

    func testCardsAreMadeAnsweredAndKept() async throws {
        let library = try Library(root: folder)
        var item = MediaItem(title: "x", path: "/x.mp4")
        item.duration = 60
        library.insert(item)
        try library.db.save(Note(overview: "o", highlights: [], actions: [], sections: [NoteSection(start: 7, title: "t", body: "b")]), for: item.id)
        FakeGemini.handler = { request, _ in
            if request.httpMethod == "POST" { return (200, [:], ["id": "j"]) }
            let cards = #"{"cards":[{"a_basis":"","b_question":"后","c_answer":"二","d_time":"0:40"},{"a_basis":"","b_question":"前","c_answer":"一","d_time":"0:07"},{"a_basis":"","b_question":"","c_answer":"x","d_time":""},{"a_basis":"","b_question":"外","c_answer":"三","d_time":"9:00"}]}"#
            return (200, [:], ["status": "completed", "model": "gemini-3.8-flash", "output_text": cards, "usage": ["total_input_tokens": 1000, "total_output_tokens": 200, "total_thought_tokens": 100, "total_cached_tokens": 400]])
        }
        let deck = CardDeck(document: VideoDocument(id: item.id, library: library), library: library)
        deck.make(ai: FakeGemini.ai(), language: "Simplified Chinese")
        try await wait { !deck.isWriting }
        XCTAssertNil(deck.error)
        XCTAssertEqual(deck.cards.map(\.question), ["前", "后", "外"])
        XCTAssertEqual(deck.cards.map(\.time), [7, 40, nil], "a time beyond the end leads nowhere")
        // What it took is noted for this video.
        XCTAssertEqual(try library.db.usage(item.id).map(\.usage), [Usage(provider: "Gemini", model: "gemini-3.8-flash", input: 1000, cached: 400, output: 300)])

        deck.showsUnknownOnly = true
        deck.answer(deck.cards[0].id, known: true)
        XCTAssertEqual(deck.shown.count, 3, "does not disappear under the pointer")
        deck.showsUnknownOnly = true
        XCTAssertEqual(deck.shown.map(\.question), ["后", "外"])
        deck.add(at: 12)
        deck.write(deck.editing!, question: " ", answer: "")
        XCTAssertEqual(deck.cards.count, 3, "an empty card is not kept")
        let again = CardDeck(document: VideoDocument(id: item.id, library: library), library: library)
        XCTAssertEqual(again.cards, deck.cards)
        XCTAssertEqual(again.known, 1)
        library.remove([item.id])
        XCTAssertTrue(try library.db.cards(item.id).isEmpty)
        XCTAssertEqual(try library.db.usage().count, 1, "what was spent stays spent")
    }

    // MARK: Costs

    func testCosts() throws {
        let before = Date(timeIntervalSince1970: 1_798_000_000), after = Date(timeIntervalSince1970: 1_800_000_000)
        let flash = Usage(provider: "Gemini", model: "gemini-3.8-flash", input: 1_000_000, cached: 500_000, output: 100_000)
        XCTAssertEqual(try XCTUnwrap(flash.cost(on: before)), 0.375 + 0.0375 + 0.375, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(flash.cost(on: after)), 0.75 + 0.075 + 0.75, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(Usage(provider: "OpenAI", model: "gpt-6.2-sol", input: 300_000, output: 10_000).cost()), 1.2 + 0.15, accuracy: 1e-9, "long requests cost more")
        XCTAssertEqual(try XCTUnwrap(Usage(provider: "OpenAI", model: "gpt-transcribe", seconds: 600).cost()), 0.045, accuracy: 1e-9)
        XCTAssertNil(Usage(provider: "Other", model: "x", input: 5).cost())

        func estimate(_ subtitles: Usage?, _ notes: Usage?, _ mode: ProcessingMode = .both, watches: Bool = false) -> CostEstimate {
            .processing(3600, hasVideo: true, mode: mode, watches: watches, subtitles: subtitles, notes: notes, watching: "gemini-4-hydrogen")
        }
        let gemini = Usage(provider: "Gemini", model: "gemini-4-hydrogen"), other = Usage(provider: "Other", model: "x")
        XCTAssertEqual(estimate(nil, nil).dollars, 0)
        XCTAssertTrue((0.2...2).contains(estimate(gemini, gemini).dollars), "\(estimate(gemini, gemini).dollars)")
        XCTAssertLessThan(estimate(gemini, gemini, .transcriptOnly).dollars, estimate(gemini, gemini).dollars)
        XCTAssertGreaterThan(estimate(nil, gemini, watches: true).dollars, estimate(nil, gemini).dollars + 0.3)
        XCTAssertEqual(estimate(nil, other).unknown, ["Other"])
        XCTAssertEqual(estimate(nil, other).dollars, 0)
    }

    // MARK: Backup

    func testBackupAndRestore() async throws {
        let root = folder.appendingPathComponent("lib"), cloud = folder.appendingPathComponent("cloud/Reelread"), files = FileManager.default
        try files.createDirectory(at: folder.appendingPathComponent("cloud"), withIntermediateDirectories: true)
        var library: Library! = try Library(root: root)
        let id = library.add(URL(fileURLWithPath: "/a.mp4"), mode: .both, folder: nil), directory = library.framesDirectory(id)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        func picture(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: directory.appendingPathComponent(name)) }
        try picture("1.jpg", "one"); try picture("2.jpg", "two"); try picture("loose.jpg", "not in the library")
        try library.db.replaceFrames([Frame(id: "a", time: 0, file: "1.jpg"), Frame(id: "b", time: 1, file: "2.jpg")], for: id)
        let day = Date(timeIntervalSince1970: 1_798_000_000)
        try Backup.save(root, library.db, to: cloud, on: day)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: cloud.appendingPathComponent("pictures").path).count, 2)

        // Later one picture is another one, and the title has changed.
        try picture("1.jpg", "one again")
        library.update(id) { $0.title = "changed" }
        for n in 1...7 { try Backup.save(root, library.db, to: cloud, on: day.addingTimeInterval(Double(n) * 86_400)) }
        var copies = Backup.snapshots(in: cloud)
        XCTAssertEqual(copies.count, Backup.kept)
        XCTAssertEqual(copies.first?.day, day.addingTimeInterval(7 * 86_400))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: cloud.appendingPathComponent("pictures").path).count, 2, "the first copy is gone, and with it what only it needed")

        // Back to one of them, after everything was lost.
        library.remove([id])
        let backup = Backup(library: library, defaults: UserDefaults(suiteName: "omni-tests-\(UUID().uuidString)")!, folder: cloud)
        await backup.prepare(copies[0])
        XCTAssertNil(backup.error)
        XCTAssertTrue(backup.isPrepared)
        library = nil
        try Backup.finishRestoring(root, on: day)
        let restored = try Library(root: root)
        XCTAssertEqual(restored.items.map(\.title), ["changed"])
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("1.jpg"), encoding: .utf8), "one again")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("before restore") }.count, 1)
        try Backup.finishRestoring(root)
        XCTAssertEqual(try Library(root: root).items.count, 1, "only once")

        // A damaged copy changes nothing.
        copies = Backup.snapshots(in: cloud)
        try Data("no".utf8).write(to: copies[0].url.appendingPathComponent("library.sqlite"))
        XCTAssertThrowsError(try Backup.prepare(copies[0], from: cloud, for: root))
        XCTAssertFalse(files.fileExists(atPath: root.appendingPathComponent("restore").path))
    }

    func testMacsSharingADriveKeepTheirOwnCopies() async throws {
        let cloud = folder.appendingPathComponent("cloud"), files = FileManager.default, day = Date(timeIntervalSince1970: 1_798_000_000)
        func library(_ name: String) throws -> Library {
            let library = try Library(root: folder.appendingPathComponent(name)), id = library.add(URL(fileURLWithPath: "/\(name).mp4"), mode: .both, folder: nil)
            try files.createDirectory(at: library.framesDirectory(id), withIntermediateDirectories: true)
            try Data(name.utf8).write(to: library.framesDirectory(id).appendingPathComponent("1.jpg"))
            try library.db.replaceFrames([Frame(id: name, time: 0, file: "1.jpg")], for: id)
            return library
        }
        let a = try library("a"), b = try library("b")
        try Backup.save(a.root, a.db, to: cloud, on: day, mac: "My Mac")
        // A picture whose list has not arrived yet.
        try Data().write(to: cloud.appendingPathComponent("pictures/coming.jpg"))
        for n in 1...9 { try Backup.save(b.root, b.db, to: cloud, on: day.addingTimeInterval(Double(n)), mac: "Other") }
        let copies = Backup.snapshots(in: cloud)
        XCTAssertEqual(copies.filter { $0.mac == "Other" }.count, Backup.kept)
        XCTAssertEqual(copies.last?.mac, "My Mac")
        XCTAssertEqual(try files.contentsOfDirectory(atPath: cloud.appendingPathComponent("pictures").path).count, 3)

        // A picture that is there but cannot be read, as without a connection, is not silently left out.
        let root = folder.appendingPathComponent("c"), pictures = cloud.appendingPathComponent("pictures")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let all = try files.contentsOfDirectory(at: pictures, includingPropertiesForKeys: nil)
        for url in all { try files.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path) }
        XCTAssertThrowsError(try Backup.prepare(copies.last!, from: cloud, for: root))
        for url in all { try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        try Backup.prepare(copies.last!, from: cloud, for: root)
        // Interrupted after the database was already in its place.
        try files.moveItem(at: root.appendingPathComponent("restore/library.sqlite"), to: root.appendingPathComponent("library.sqlite"))
        try Backup.finishRestoring(root)
        let restored = try Library(root: root)
        XCTAssertEqual(restored.items.count, 1)
        XCTAssertTrue(files.fileExists(atPath: restored.framesDirectory(restored.items[0].id).appendingPathComponent("1.jpg").path))
    }

    // MARK: Recording

    private func sound(_ time: Double, _ frequency: Double, channels: Int) -> CMSampleBuffer {
        let count = 4800, format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: AVAudioChannelCount(channels), interleaved: true)!
        var values = [Float](), block: CMBlockBuffer?, sample: CMSampleBuffer?
        for i in 0..<count { for _ in 0..<channels { values.append(0.3 * Float(sin((time + Double(i) / 48_000) * frequency * 2 * .pi))) } }
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: values.count * 4, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: values.count * 4, flags: 0, blockBufferOut: &block)
        CMBlockBufferReplaceDataBytes(with: values, blockBuffer: block!, offsetIntoDestination: 0, dataLength: values.count * 4)
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format.formatDescription, sampleCount: count, presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 48_000), packetDescriptions: nil, sampleBufferOut: &sample)
        return sample!
    }

    private func picture(_ time: Double) -> CMSampleBuffer {
        var pixels: CVPixelBuffer?, format: CMVideoFormatDescription?, sample: CMSampleBuffer?
        CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels!, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 600), decodeTimeStamp: .invalid)
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels!, formatDescription: format!, sampleTiming: &timing, sampleBufferOut: &sample)
        return sample!
    }

    /// Like the system delivers it: the clock does not begin at zero, and nothing new on the screen after the second picture.
    private func record(_ name: String, picture shows: Bool, system: Bool, microphone: Bool, seconds: Double = 6) async throws -> RecordingWriter {
        let writer = try RecordingWriter(folder.appendingPathComponent(name), picture: shows ? CGSize(width: 640, height: 360) : nil, system: system, microphone: microphone)
        for n in 0..<Int(seconds * 10) {
            let time = 5000 + Double(n) / 10
            if shows, n == 1 || n == 5 { writer.append(picture(time), .picture) }
            if system { writer.append(sound(time, 440, channels: 2), .system) }
            if microphone { writer.append(sound(time, 880, channels: 1), .microphone) }
            try await Task.sleep(for: .milliseconds(4))
        }
        return writer
    }

    func testARecordingBecomesOneFile() async throws {
        let writer = try await record("a.mov", picture: true, system: true, microphone: true)
        let result = await writer.finish()
        XCTAssertEqual(result, .complete)
        let file = await RecordingWriter.mixed(writer.url), info = try await MediaTools.probe(file)
        XCTAssertEqual(file.lastPathComponent, "a.mp4")
        XCTAssertFalse(FileManager.default.fileExists(atPath: writer.url.path))
        XCTAssertTrue(info.hasVideo && info.hasAudio)
        XCTAssertEqual(info.duration, 5.9, accuracy: 0.25, "as long as the sound, though the picture stood still")
        let asset = AVURLAsset(url: file), tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1)
        // Both sides are in it.
        let reader = try AVAssetReader(asset: asset), output = AVAssetReaderTrackOutput(track: tracks[0], outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false])
        reader.add(output)
        reader.startReading()
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() { try buffer.withAudioBufferList { list, _ in samples += UnsafeBufferPointer<Float>(list[0]) } }
        func strength(_ frequency: Double) -> Double {
            var a = 0.0, b = 0.0
            for (n, value) in samples[48_000..<96_000].enumerated() {
                let angle = Double(n) / 48_000 * frequency * 2 * .pi
                a += Double(value) * cos(angle)
                b += Double(value) * sin(angle)
            }
            return hypot(a, b) / 24_000
        }
        XCTAssertGreaterThan(strength(440), 0.05)
        XCTAssertGreaterThan(strength(880), 0.05)
        XCTAssertLessThan(strength(600), 0.01)
    }

    func testARecordingOfSoundAlone() async throws {
        let writer = try await record("b.mov", picture: false, system: false, microphone: true)
        _ = await writer.finish()
        let file = await RecordingWriter.mixed(writer.url), info = try await MediaTools.probe(file)
        XCTAssertEqual(file.pathExtension, "m4a")
        XCTAssertFalse(info.hasVideo)
        XCTAssertEqual(info.duration, 6, accuracy: 0.25)
        let nothing = try RecordingWriter(folder.appendingPathComponent("c.mov"), picture: nil, system: true, microphone: false)
        let result = await nothing.finish()
        XCTAssertEqual(result, .empty)
    }

    /// One slide for a long time: nothing new on the screen, but someone goes on speaking.
    func testAStillScreenHoldsNothingUp() async throws {
        let writer = try await record("g.mov", picture: true, system: true, microphone: true, seconds: 60)
        try await Task.sleep(for: .milliseconds(500))
        // What is in the file already, should the power go now.
        let copy = folder.appendingPathComponent("h.mov")
        try FileManager.default.copyItem(at: writer.url, to: copy)
        let saved = (try? await AVURLAsset(url: copy).load(.duration).seconds) ?? 0
        XCTAssertGreaterThan(saved, 48)
        let result = await writer.finish()
        XCTAssertEqual(result, .complete)
        let file = await RecordingWriter.mixed(writer.url), asset = AVURLAsset(url: file)
        let track = try await asset.loadTracks(withMediaType: .audio)[0]
        let reader = try AVAssetReader(asset: asset), output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 8000, AVNumberOfChannelsKey: 1, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false])
        reader.add(output)
        reader.startReading()
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() { try buffer.withAudioBufferList { list, _ in samples += UnsafeBufferPointer<Float>(list[0]) } }
        let silent = stride(from: 0, to: samples.count - 800, by: 800).count { n in samples[n..<n + 800].allSatisfy { abs($0) < 0.02 } }
        XCTAssertEqual(Double(samples.count) / 8000, 59.9, accuracy: 0.5)
        XCTAssertLessThan(silent, 5, "tenths of a second without sound")
    }

    func testWhatWasRecordedBeforeTheDiskWasFullIsKept() async throws {
        func hdiutil(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            (process.arguments, process.standardOutput, process.standardError) = (arguments, FileHandle.nullDevice, FileHandle.nullDevice)
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw XCTSkip("no disk image could be made") }
        }
        let image = folder.appendingPathComponent("small.dmg"), disk = folder.appendingPathComponent("small", isDirectory: true)
        try hdiutil(["create", "-size", "4m", "-fs", "HFS+", "-volname", "small", image.path])
        try hdiutil(["attach", image.path, "-nobrowse", "-mountpoint", disk.path])
        defer { try? hdiutil(["detach", disk.path, "-force"]) }
        let free = try disk.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
        try Data(count: max(0, free - 400_000)).write(to: disk.appendingPathComponent("filler"))
        let writer = try RecordingWriter(disk.appendingPathComponent("a.mov"), picture: nil, system: true, microphone: false), told = expectation(description: "told")
        writer.whenFailed { told.fulfill() }
        for n in 0..<600 { writer.append(sound(5000 + Double(n) / 10, 440, channels: 2), .system); try await Task.sleep(for: .milliseconds(5)) }
        await fulfillment(of: [told], timeout: 5)
        let result = await writer.finish()
        XCTAssertEqual(result, .cutOff)
        let info = try await MediaTools.probe(await RecordingWriter.mixed(writer.url))
        XCTAssertGreaterThan(info.duration, 4)
    }

    func testARecordingThatWasCutOffIsPickedUp() async throws {
        // Never finished, as after a power cut.
        let writer = try await record("d.mov", picture: false, system: true, microphone: true, seconds: 14)
        try await Task.sleep(for: .milliseconds(500))
        let suite = "omni-tests-\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let copy = folder.appendingPathComponent("e.mov")
        try FileManager.default.copyItem(at: writer.url, to: copy)
        defaults.set(copy.path, forKey: "recordingNow")
        let recorder = Recorder(defaults: defaults, folder: folder)
        var found: URL?
        recorder.finished = { found = $0 }
        recorder.recover()
        try await wait { found != nil }
        let duration = try await MediaTools.probe(XCTUnwrap(found)).duration
        XCTAssertGreaterThan(duration, 4)
        XCTAssertNil(defaults.string(forKey: "recordingNow"))
        _ = await writer.finish()
    }
}
