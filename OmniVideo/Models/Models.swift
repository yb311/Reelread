import Foundation

/// How a video is laid out as notes. Detected automatically, and switchable by the user.
enum ContentKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case general, lecture, tutorial, conversation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: L("通用")
        case .lecture: L("讲解")
        case .tutorial: L("教程")
        case .conversation: L("对话")
        }
    }

    var symbol: String {
        switch self {
        case .general: "doc.richtext"
        case .lecture: "text.below.photo"
        case .tutorial: "list.number"
        case .conversation: "person.2"
        }
    }

    var explanation: String {
        switch self {
        case .general: L("按内容分段的图文摘要")
        case .lecture: L("画面配讲解，提取公式和代码")
        case .tutorial: L("带截图的分步说明")
        case .conversation: L("话题、结论和待办")
        }
    }
}

/// What to produce for a file.
enum ProcessingMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case both, transcriptOnly, notesOnly

    var id: String { rawValue }
    var wantsTranscript: Bool { self != .notesOnly }
    var wantsNotes: Bool { self != .transcriptOnly }

    var title: String {
        switch self {
        case .both: L("字幕和笔记")
        case .transcriptOnly: L("只要字幕")
        case .notesOnly: L("只要笔记")
        }
    }
}

enum ItemStatus: String, Codable, Sendable {
    /// Waiting for its turn.
    case queued
    case working
    /// Frames are ready locally; the rest needs a Gemini API key.
    case needsKey
    /// Stopped by the user.
    case stopped
    case ready
    case failed
}

struct MediaItem: Identifiable, Hashable, Sendable {
    var id: String = UUID().uuidString
    var title: String
    var path: String
    var bookmark: Data?
    var duration: Double = 0
    var hasVideo = true
    var fileSize: Int64 = 0
    var addedAt = Date()
    var kind: ContentKind = .general
    /// Set when the user picked the layout, so reprocessing does not override it.
    var kindIsManual = false
    var mode: ProcessingMode = .both
    var folderID: String?
    var tags: [String] = []
    var status: ItemStatus = .queued
    var error: String?
    var coverFrame: String?
    var lastPosition: Double = 0
    var overview: String = ""

    /// Results imported from a file have no media to play.
    var hasMedia: Bool { !path.isEmpty }
}

struct Folder: Identifiable, Hashable, Sendable {
    var id: String = UUID().uuidString
    var name: String
}

/// A still picked from the video.
struct Frame: Identifiable, Hashable, Sendable {
    var id: String
    var time: Double
    /// File name inside the item's frames directory.
    var file: String
    /// Taken by the user, not picked automatically.
    var isCaptured: Bool { id.contains("/u") }
}

/// A line of text in the picture, for as long as it stays there.
struct ScreenLine: Hashable, Sendable {
    var start: Double
    var end: Double
    /// Reading order among the lines shown at the same time.
    var place: Double
    var text: String
}

struct TranscriptLine: Identifiable, Hashable, Codable, Sendable {
    var id: String = UUID().uuidString
    var start: Double
    var end: Double
    var speaker: String
    var text: String
    var translation = ""
}

struct Snippet: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case code, formula }
    var id: String = UUID().uuidString
    var kind: Kind
    /// Programming language for code, LaTeX source for formulas.
    var detail: String
    var text: String
}

struct NoteSection: Codable, Hashable, Identifiable, Sendable {
    var id: String = UUID().uuidString
    var start: Double
    var title: String
    var body: String
    var frameIDs: [String] = []
    var snippets: [Snippet] = []
    /// Optional, because notes written by earlier versions do not have it.
    var diagrams: [Diagram]?
    /// What is pointed out in the stills, by their name in the text.
    var marks: [String: [StillMark]]?

    /// How the section shows its point, as in `Prompts`.
    var form: String {
        for block in MarkdownText.blocks(body) {
            switch block {
            case .table: return "table"
            case .quote: return "quote"
            case .callout: return "box"
            case .placed(let list): return list.count > 1 ? "row" : list[0].isSide ? "beside" : "large"
            default: continue
            }
        }
        return "none"
    }

    /// Where a section begins, judging by its stills. A still closes its scene, so the section
    /// starts with the still before.
    static func start(_ ids: [String], among frames: [Frame]) -> Double? {
        guard let first = frames.filter({ ids.contains($0.id) }).map(\.time).min() else { return nil }
        return frames.map(\.time).filter { $0 < first }.max() ?? 0
    }
}

struct ActionItem: Codable, Hashable, Identifiable, Sendable {
    var id: String = UUID().uuidString
    var text: String
    var owner: String
    var time: Double?
    var done = false
}

struct Highlight: Codable, Hashable, Identifiable, Sendable {
    var id: String = UUID().uuidString
    var text: String
    var time: Double?
}

struct Note: Codable, Hashable, Sendable {
    var overview: String
    var highlights: [Highlight]
    var actions: [ActionItem]
    var sections: [NoteSection]
    /// Diagrams of the whole recording, such as its mind map.
    var diagrams: [Diagram]?
}

struct ChatMessage: Identifiable, Hashable, Sendable {
    var id: String = UUID().uuidString
    var fromUser: Bool
    var text: String
}

/// Where processing has got to, so quitting the app never loses finished work.
struct Checkpoint: Codable, Hashable, Sendable {
    var framesDone = false
    /// Seconds of audio already transcribed and saved.
    var transcribedUntil: Double = 0
    var transcriptDone = false
    var notesDone = false
    /// Gemini background job being waited for.
    var pendingJob: String?
    var pendingChunkEnd: Double?
    /// Audio stored at Gemini for the pending job, deleted once the job is over.
    var uploadedFile: String?
    // Optional, because checkpoints saved by earlier versions do not have them.
    /// The text in the picture has been read.
    var textDone: Bool?
    /// The user asked for a translation, so it is made even where it is off or seems unneeded.
    var wantsTranslation: Bool?
    var translationDone: Bool?
    /// The part of the video the AI is to watch itself.
    var watch: Watch?
    /// The parts of a long recording whose notes are written.
    var draft: NoteDraft?
    /// The stills picked for the notes being written. Kept, because a waiting job refers to them.
    var stills: [ChosenStill]?
}

/// Notes of a long recording, which are written part by part.
struct NoteDraft: Codable, Hashable, Sendable {
    /// Where the next part begins.
    var until = 0.0
    var kind: ContentKind?
    var tags: [String] = []
    var cover: String?
    /// What each part is about.
    var overviews: [String] = []
    /// What is still to be written, for models that write one section at a time.
    var outline: [Stretch]?
    /// What is still to be pointed out in the stills. Nil until it has been chosen.
    var toMark: [Pointed]?
    /// Everything so far, with times of the whole recording.
    var note = Note(overview: "", highlights: [], actions: [], sections: [])
}

/// Something to be marked in a still of the notes.
struct Pointed: Codable, Hashable, Sendable {
    var still: String
    var what: String
}

/// One section to be written, and the part of the recording it is about.
struct Stretch: Codable, Hashable, Sendable {
    var start: Double
    var end: Double
    var title: String
}

extension Note {
    /// The same notes for a part that begins `offset` seconds into the recording.
    func moved(by offset: Double) -> Note {
        func moved(_ diagrams: [Diagram]?) -> [Diagram]? {
            diagrams?.map { diagram in
                var diagram = diagram
                for i in diagram.items.indices { diagram.items[i].time = diagram.items[i].time.map { $0 + offset } }
                return diagram
            }
        }
        var note = self
        for i in note.highlights.indices { note.highlights[i].time = note.highlights[i].time.map { $0 + offset } }
        for i in note.actions.indices { note.actions[i].time = note.actions[i].time.map { $0 + offset } }
        for i in note.sections.indices {
            note.sections[i].start += offset
            note.sections[i].diagrams = moved(note.sections[i].diagrams)
        }
        note.diagrams = moved(note.diagrams)
        return note
    }
}

struct Watch: Codable, Hashable, Sendable {
    var start: Double
    var end: Double
    /// The notes are written again from the whole video, instead of adding to them.
    var isWhole: Bool
    /// Part of processing from the start, not asked for later. Then there may be nothing to go back to.
    var isDefault: Bool?

    /// Decided on before the length is known.
    static let whole = Watch(start: 0, end: 0, isWhole: true, isDefault: true)
}

enum SearchSource: String, CaseIterable, Identifiable, Sendable {
    case screen, speech, note, title
    var id: String { rawValue }
    var label: String {
        switch self {
        case .screen: L("画面")
        case .speech: L("语音")
        case .note: L("笔记")
        case .title: L("标题")
        }
    }
}

struct SearchHit: Identifiable, Hashable, Sendable {
    let id: Int64
    let itemID: String
    let source: SearchSource
    let time: Double
    let text: String
}

extension [Frame] {
    /// The still of the scene on screen at `time`. Stills are taken at the end of their scene, so
    /// that is the next one, not the previous one.
    func showing(at time: Double) -> Frame? { first { $0.time >= time - 0.5 } ?? last }
}
