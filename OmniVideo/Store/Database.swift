import Foundation
import SQLite3

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

struct DatabaseError: LocalizedError {
    let message: String
    var errorDescription: String? { L("资料库读写失败：%@", message) }
}

/// Small SQLite wrapper. Calls are serialized by a lock, so it can be used from any thread.
final class Database: @unchecked Sendable {
    enum Value {
        case text(String), real(Double), int(Int64), blob(Data), null
        static func optional(_ s: String?) -> Value { s.map(Value.text) ?? .null }
    }

    struct Row {
        fileprivate let statement: OpaquePointer
        func string(_ i: Int32) -> String {
            sqlite3_column_text(statement, i).map { String(cString: $0) } ?? ""
        }
        func optionalString(_ i: Int32) -> String? {
            sqlite3_column_type(statement, i) == SQLITE_NULL ? nil : string(i)
        }
        func double(_ i: Int32) -> Double { sqlite3_column_double(statement, i) }
        func optionalDouble(_ i: Int32) -> Double? { sqlite3_column_type(statement, i) == SQLITE_NULL ? nil : double(i) }
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(statement, i) }
        func data(_ i: Int32) -> Data? {
            guard let bytes = sqlite3_column_blob(statement, i) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, i)))
        }
    }

    private var handle: OpaquePointer?
    private let lock = NSRecursiveLock()

    init(url: URL) throws {
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else { throw failure() }
        sqlite3_busy_timeout(handle, 3000)
        try run("PRAGMA journal_mode = WAL")
        try run("PRAGMA foreign_keys = ON")
        try migrate(url)
    }

    deinit { sqlite3_close(handle) }

    /// Its files can be moved from here on.
    func close() { lock.withLock { sqlite3_close(handle); handle = nil } }

    private func failure() -> DatabaseError {
        DatabaseError(message: handle.map { String(cString: sqlite3_errmsg($0)) } ?? L("无法打开"))
    }

    func run(_ sql: String, _ values: [Value] = []) throws {
        try query(sql, values) { _ in () }
    }

    @discardableResult
    func query<T>(_ sql: String, _ values: [Value] = [], _ map: (Row) throws -> T) throws -> [T] {
        lock.lock()
        defer { lock.unlock() }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw failure()
        }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let i = Int32(offset + 1)
            switch value {
            case .text(let s): sqlite3_bind_text(statement, i, s, -1, transient)
            case .real(let d): sqlite3_bind_double(statement, i, d)
            case .int(let n): sqlite3_bind_int64(statement, i, n)
            case .blob(let d):
                _ = d.withUnsafeBytes { sqlite3_bind_blob(statement, i, $0.baseAddress, Int32(d.count), transient) }
            case .null: sqlite3_bind_null(statement, i)
            }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(try map(Row(statement: statement)))
            case SQLITE_DONE: return rows
            default: throw failure()
            }
        }
    }

    func transaction(_ body: () throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        try run("BEGIN IMMEDIATE")
        do {
            try body()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    private func migrate(_ url: URL) throws {
        let version = try query("PRAGMA user_version") { $0.int(0) }.first ?? 0
        if version < 1 { try createTables() }
        if version < 2 { try upgradeToTranslations(url, version) }
        if version < 3 { try addScreen() }
        if version < 5 { try addCardsAndUsage(version) }
    }

    private func addCardsAndUsage(_ version: Int64) throws {
        if version < 4 { try addTextProgress() }
        try transaction {
            for sql in [
                """
                CREATE TABLE cards (id TEXT PRIMARY KEY, item_id TEXT NOT NULL REFERENCES items(id) ON DELETE CASCADE,
                  position INTEGER NOT NULL, question TEXT NOT NULL, answer TEXT NOT NULL, time REAL, known INTEGER NOT NULL)
                """,
                "CREATE INDEX cards_item ON cards(item_id, position)",
                // Stays when a video is removed: what it cost was still spent.
                """
                CREATE TABLE usage (id INTEGER PRIMARY KEY, item TEXT NOT NULL, provider TEXT NOT NULL, model TEXT NOT NULL, input INTEGER NOT NULL,
                  cached INTEGER NOT NULL, output INTEGER NOT NULL, seconds REAL NOT NULL, day REAL NOT NULL)
                """,
                "CREATE INDEX usage_item ON usage(item)",
                "PRAGMA user_version = 5",
            ] { try run(sql) }
        }
    }

    private func addTextProgress() throws {
        try transaction {
            for sql in [
                // How far the text in the picture has been read, in seconds.
                "ALTER TABLE items ADD COLUMN text_until REAL NOT NULL DEFAULT 0",
                "CREATE INDEX search_time ON search(item_id, source, time)",
                "DROP INDEX IF EXISTS search_item",
                "PRAGMA user_version = 4",
            ] { try run(sql) }
        }
    }

    private func addScreen() throws {
        try transaction {
            for sql in [
                """
                CREATE TABLE screen (item_id TEXT NOT NULL REFERENCES items(id) ON DELETE CASCADE,
                  start REAL NOT NULL, end REAL NOT NULL, place REAL NOT NULL, text TEXT NOT NULL)
                """,
                "CREATE INDEX screen_item ON screen(item_id, start)",
                "PRAGMA user_version = 3",
            ] { try run(sql) }
            // Times beyond the end of the video used to be moved to its last moment.
            for item in try items() where item.duration > 0 {
                guard var note = try note(item.id) else { continue }
                let frames = try frames(item.id)
                var previous = 0.0
                for i in note.sections.indices {
                    if i > 0, note.sections[i].start >= item.duration - 0.5 {
                        note.sections[i].start = max(previous, NoteSection.start(note.sections[i].frameIDs, among: frames) ?? previous)
                    }
                    previous = note.sections[i].start
                }
                if note != (try self.note(item.id)) { try write(note, for: item.id) }
            }
        }
    }

    private func upgradeToTranslations(_ url: URL, _ version: Int64) throws {
        if version == 1 {
            let copy = url.deletingPathExtension().appendingPathExtension("v1.sqlite")
            if !FileManager.default.fileExists(atPath: copy.path) { try run("VACUUM INTO ?", [.text(copy.path)]) }
        }
        try transaction {
            for sql in [
                "ALTER TABLE frames ADD COLUMN caption TEXT NOT NULL DEFAULT ''",
                "ALTER TABLE frames ADD COLUMN useful INTEGER NOT NULL DEFAULT 1",
                "ALTER TABLE frames ADD COLUMN is_read INTEGER NOT NULL DEFAULT 0",
                "ALTER TABLE lines ADD COLUMN translation TEXT NOT NULL DEFAULT ''",
                "PRAGMA user_version = 2",
            ] { try run(sql) }
            // Subtitles made before long lines were split automatically.
            for id in try query("SELECT DISTINCT item_id FROM lines", [], { $0.string(0) }) {
                let old = try lines(id), new = Subtitles.split(old)
                if new != old { try write(new, for: id) }
            }
        }
    }

    private func createTables() throws {
        try transaction {
            for sql in [
                "CREATE TABLE folders (id TEXT PRIMARY KEY, name TEXT NOT NULL)",
                """
                CREATE TABLE items (
                  id TEXT PRIMARY KEY, title TEXT NOT NULL, path TEXT NOT NULL, bookmark BLOB,
                  duration REAL NOT NULL, has_video INTEGER NOT NULL, file_size INTEGER NOT NULL,
                  added_at REAL NOT NULL, kind TEXT NOT NULL, kind_manual INTEGER NOT NULL,
                  folder_id TEXT REFERENCES folders(id) ON DELETE SET NULL, tags TEXT NOT NULL,
                  status TEXT NOT NULL, error TEXT, cover TEXT, last_position REAL NOT NULL,
                  overview TEXT NOT NULL, mode TEXT NOT NULL, checkpoint TEXT)
                """,
                """
                CREATE TABLE frames (id TEXT PRIMARY KEY, item_id TEXT NOT NULL REFERENCES items(id) ON DELETE CASCADE,
                  time REAL NOT NULL, file TEXT NOT NULL, text TEXT NOT NULL)
                """,
                """
                CREATE TABLE lines (id TEXT PRIMARY KEY, item_id TEXT NOT NULL REFERENCES items(id) ON DELETE CASCADE,
                  start REAL NOT NULL, end REAL NOT NULL, speaker TEXT NOT NULL, text TEXT NOT NULL)
                """,
                "CREATE TABLE notes (item_id TEXT PRIMARY KEY REFERENCES items(id) ON DELETE CASCADE, json BLOB NOT NULL)",
                """
                CREATE TABLE chat (seq INTEGER PRIMARY KEY, id TEXT NOT NULL, scope TEXT NOT NULL,
                  from_user INTEGER NOT NULL, text TEXT NOT NULL)
                """,
                """
                CREATE TABLE search (id INTEGER PRIMARY KEY, item_id TEXT NOT NULL REFERENCES items(id) ON DELETE CASCADE,
                  source TEXT NOT NULL, time REAL NOT NULL, text TEXT NOT NULL)
                """,
                "CREATE INDEX frames_item ON frames(item_id, time)",
                "CREATE INDEX lines_item ON lines(item_id, start)",
                "CREATE INDEX chat_scope ON chat(scope)",
                "CREATE INDEX search_item ON search(item_id, source)",
                "PRAGMA user_version = 1",
            ] { try run(sql) }
        }
    }
}

// MARK: - Records

extension Database {
    private static let itemColumns = """
    id, title, path, bookmark, duration, has_video, file_size, added_at, kind, kind_manual, \
    folder_id, tags, status, error, cover, last_position, overview, mode
    """

    func items() throws -> [MediaItem] {
        try query("SELECT \(Self.itemColumns) FROM items ORDER BY added_at DESC") { r in
            MediaItem(
                id: r.string(0), title: r.string(1), path: r.string(2), bookmark: r.data(3),
                duration: r.double(4), hasVideo: r.int(5) != 0, fileSize: r.int(6),
                addedAt: Date(timeIntervalSince1970: r.double(7)),
                kind: ContentKind(rawValue: r.string(8)) ?? .general, kindIsManual: r.int(9) != 0,
                mode: ProcessingMode(rawValue: r.string(17)) ?? .both,
                folderID: r.optionalString(10),
                tags: (try? JSONDecoder().decode([String].self, from: Data(r.string(11).utf8))) ?? [],
                status: ItemStatus(rawValue: r.string(12)) ?? .failed, error: r.optionalString(13),
                coverFrame: r.optionalString(14), lastPosition: r.double(15), overview: r.string(16))
        }
    }

    func save(_ item: MediaItem) throws {
        let tags = String(decoding: try JSONEncoder().encode(item.tags), as: UTF8.self)
        try transaction {
            // Upsert (not REPLACE), which would cascade-delete the item's frames and notes.
            try run("""
            INSERT INTO items (\(Self.itemColumns)) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET title=excluded.title, path=excluded.path, bookmark=excluded.bookmark,
              duration=excluded.duration, has_video=excluded.has_video, file_size=excluded.file_size,
              kind=excluded.kind, kind_manual=excluded.kind_manual, folder_id=excluded.folder_id,
              tags=excluded.tags, status=excluded.status, error=excluded.error, cover=excluded.cover,
              last_position=excluded.last_position, overview=excluded.overview, mode=excluded.mode
            """, [
                .text(item.id), .text(item.title), .text(item.path), item.bookmark.map(Value.blob) ?? .null,
                .real(item.duration), .int(item.hasVideo ? 1 : 0), .int(item.fileSize),
                .real(item.addedAt.timeIntervalSince1970), .text(item.kind.rawValue),
                .int(item.kindIsManual ? 1 : 0), .optional(item.folderID), .text(tags),
                .text(item.status.rawValue), .optional(item.error), .optional(item.coverFrame),
                .real(item.lastPosition), .text(item.overview), .text(item.mode.rawValue),
            ])
            try index(item.id, .title, [(0, ([item.title] + item.tags).joined(separator: " "))])
        }
    }

    func deleteItem(_ id: String) throws {
        try run("DELETE FROM items WHERE id = ?", [.text(id)])
        try clearChat(id)
    }

    func folders() throws -> [Folder] {
        try query("SELECT id, name FROM folders ORDER BY name COLLATE NOCASE") { Folder(id: $0.string(0), name: $0.string(1)) }
    }

    func save(_ folder: Folder) throws {
        try run("INSERT INTO folders VALUES (?,?) ON CONFLICT(id) DO UPDATE SET name = excluded.name",
                [.text(folder.id), .text(folder.name)])
    }

    func deleteFolder(_ id: String) throws { try run("DELETE FROM folders WHERE id = ?", [.text(id)]) }

    func checkpoint(_ itemID: String) throws -> Checkpoint {
        let json = try query("SELECT checkpoint FROM items WHERE id = ?", [.text(itemID)]) { $0.optionalString(0) }
            .first.flatMap { $0 }
        return json.flatMap { try? JSONDecoder().decode(Checkpoint.self, from: Data($0.utf8)) } ?? Checkpoint()
    }

    func save(_ checkpoint: Checkpoint, for itemID: String) throws {
        let json = String(decoding: try JSONEncoder().encode(checkpoint), as: UTF8.self)
        try run("UPDATE items SET checkpoint = ? WHERE id = ?", [.text(json), .text(itemID)])
    }

    func frames(_ itemID: String) throws -> [Frame] {
        try query("SELECT id, time, file FROM frames WHERE item_id = ? ORDER BY time", [.text(itemID)]) {
            Frame(id: $0.string(0), time: $0.double(1), file: $0.string(2))
        }
    }

    func replaceFrames(_ frames: [Frame], for itemID: String) throws {
        try transaction {
            // Pictures the user took stay.
            try run("DELETE FROM frames WHERE item_id = ? AND id NOT LIKE '%/u%'", [.text(itemID)])
            for f in frames { try insert(f, itemID) }
        }
    }

    /// All text that appears in the picture.
    func screen(_ itemID: String) throws -> [ScreenLine] {
        try query("SELECT start, end, place, text FROM screen WHERE item_id = ? ORDER BY start, place", [.text(itemID)]) {
            ScreenLine(start: $0.double(0), end: $0.double(1), place: $0.double(2), text: $0.string(3))
        }
    }

    func replaceScreen(_ lines: [ScreenLine], for itemID: String) throws {
        try transaction {
            try run("DELETE FROM screen WHERE item_id = ?", [.text(itemID)])
            for l in lines {
                try run("INSERT INTO screen (item_id, start, end, place, text) VALUES (?,?,?,?,?)",
                        [.text(itemID), .real(l.start), .real(l.end), .real(l.place), .text(l.text)])
            }
            try index(itemID, .screen, lines.map { ($0.start, $0.text) })
        }
    }

    func textProgress(_ itemID: String) throws -> Double {
        try query("SELECT text_until FROM items WHERE id = ?", [.text(itemID)]) { $0.double(0) }.first ?? 0
    }

    func setTextProgress(_ time: Double, for itemID: String) throws {
        try run("UPDATE items SET text_until = ? WHERE id = ?", [.real(time), .text(itemID)])
    }

    /// Adds the part that begins at `start`; the first part replaces what was there. `progress`
    /// is where reading goes on after an interruption.
    func addScreen(_ lines: [ScreenLine], from start: Double, progress: Double, for itemID: String) throws {
        try transaction {
            var lines = lines
            if start == 0 {
                try run("DELETE FROM screen WHERE item_id = ?", [.text(itemID)])
                try index(itemID, .screen, [])
            } else {
                let step = ScreenReader.step(.infinity)
                let old = try query("SELECT start, end, place, text FROM screen WHERE item_id = ? AND end > ?", [.text(itemID), .real(start - step * 2)]) {
                    ScreenLine(start: $0.double(0), end: $0.double(1), place: $0.double(2), text: $0.string(3))
                }
                let joined = ScreenReader.join(old, lines, at: start, step: step)
                for (line, end) in joined.longer {
                    try run("UPDATE screen SET end = ? WHERE item_id = ? AND start = ? AND place = ? AND text = ?",
                            [.real(end), .text(itemID), .real(line.start), .real(line.place), .text(line.text)])
                }
                lines = joined.new
            }
            for l in lines {
                try run("INSERT INTO screen (item_id, start, end, place, text) VALUES (?,?,?,?,?)",
                        [.text(itemID), .real(l.start), .real(l.end), .real(l.place), .text(l.text)])
                try insertSearch(itemID, .screen, l.start, l.text)
            }
            try setTextProgress(progress, for: itemID)
        }
    }

    func add(_ frame: Frame, to itemID: String) throws {
        try insert(frame, itemID)
    }

    private func insert(_ f: Frame, _ itemID: String) throws {
        try run("INSERT INTO frames (id, item_id, time, file, text) VALUES (?,?,?,?,'')",
                [.text(f.id), .text(itemID), .real(f.time), .text(f.file)])
    }

    func lines(_ itemID: String) throws -> [TranscriptLine] {
        try query("SELECT id, start, end, speaker, text, translation FROM lines WHERE item_id = ? ORDER BY start, rowid", [.text(itemID)]) {
            TranscriptLine(id: $0.string(0), start: $0.double(1), end: $0.double(2), speaker: $0.string(3), text: $0.string(4), translation: $0.string(5))
        }
    }

    func replaceLines(_ lines: [TranscriptLine], for itemID: String) throws {
        try transaction { try write(lines, for: itemID) }
    }

    /// Adds the part of a transcript that begins at `start`, without touching what comes before.
    func append(_ lines: [TranscriptLine], from start: Double, to itemID: String) throws {
        try transaction {
            // The last line was only given an end by guessing how long it takes to say.
            if let first = lines.first {
                try run("UPDATE lines SET end = MAX(start, ?) WHERE item_id = ? AND end > ?", [.real(first.start), .text(itemID), .real(first.start)])
            }
            for l in lines {
                try insert(l, itemID)
                try insertSearch(itemID, .speech, l.start, Self.searchText(l))
            }
        }
    }

    private func insert(_ l: TranscriptLine, _ itemID: String) throws {
        try run("INSERT INTO lines (id, item_id, start, end, speaker, text, translation) VALUES (?,?,?,?,?,?,?)",
                [.text(l.id), .text(itemID), .real(l.start), .real(l.end), .text(l.speaker), .text(l.text), .text(l.translation)])
    }

    private func write(_ lines: [TranscriptLine], for itemID: String) throws {
        try run("DELETE FROM lines WHERE item_id = ?", [.text(itemID)])
        for l in lines { try insert(l, itemID) }
        try indexLines(lines, itemID)
    }

    /// `texts` maps line ids to their translation.
    func setTranslations(_ texts: [String: String], for itemID: String) throws {
        try transaction {
            for (id, text) in texts {
                guard var line = try query("SELECT start, end, speaker, text, translation FROM lines WHERE id = ?", [.text(id)], {
                    TranscriptLine(id: id, start: $0.double(0), end: $0.double(1), speaker: $0.string(2), text: $0.string(3), translation: $0.string(4))
                }).first else { continue }
                let old = Self.searchText(line)
                line.translation = text
                try run("UPDATE lines SET translation = ? WHERE id = ?", [.text(text), .text(id)])
                try run("UPDATE search SET text = ? WHERE item_id = ? AND source = ? AND time = ? AND text = ?",
                        [.text(Self.searchText(line)), .text(itemID), .text(SearchSource.speech.rawValue), .real(line.start), .text(old)])
            }
        }
    }

    func clearTranslations(_ itemID: String) throws {
        try transaction {
            try run("UPDATE lines SET translation = '' WHERE item_id = ?", [.text(itemID)])
            try indexLines(lines(itemID), itemID)
        }
    }

    private func indexLines(_ lines: [TranscriptLine], _ itemID: String) throws {
        try index(itemID, .speech, lines.map { ($0.start, Self.searchText($0)) })
    }

    private static func searchText(_ line: TranscriptLine) -> String {
        line.translation.isEmpty ? line.text : line.text + "\n" + line.translation
    }

    func note(_ itemID: String) throws -> Note? {
        try query("SELECT json FROM notes WHERE item_id = ?", [.text(itemID)]) { $0.data(0) }
            .first.flatMap { $0 }.flatMap { try? JSONDecoder().decode(Note.self, from: $0) }
    }

    func save(_ note: Note, for itemID: String) throws {
        try transaction { try write(note, for: itemID) }
    }

    private func write(_ note: Note, for itemID: String) throws {
        let json = try JSONEncoder().encode(note)
        do {
            try run("INSERT INTO notes VALUES (?,?) ON CONFLICT(item_id) DO UPDATE SET json = excluded.json",
                    [.text(itemID), .blob(json)])
            var entries: [(Double, String)] = [(0, Marker.plain(note.overview))]
            entries += note.highlights.map { ($0.time ?? 0, Marker.plain($0.text)) }
            entries += note.actions.map { ($0.time ?? 0, $0.text) }
            entries += note.sections.map { s in
                (s.start, ([s.title, s.plainBody] + s.snippets.map(\.text) + (s.marks ?? [:]).values.flatMap { $0.map(\.text) }).joined(separator: "\n"))
            }
            try index(itemID, .note, entries.filter { !$0.1.isEmpty })
        }
    }

    /// `scope` is an item id, or a fixed name for the library-wide conversation.
    func chat(_ scope: String) throws -> [ChatMessage] {
        try query("SELECT id, from_user, text FROM chat WHERE scope = ? ORDER BY seq", [.text(scope)]) {
            ChatMessage(id: $0.string(0), fromUser: $0.int(1) != 0, text: $0.string(2))
        }
    }

    func add(_ message: ChatMessage, to scope: String) throws {
        try run("INSERT INTO chat (id, scope, from_user, text) VALUES (?,?,?,?)",
                [.text(message.id), .text(scope), .int(message.fromUser ? 1 : 0), .text(message.text)])
    }

    func clearChat(_ scope: String) throws { try run("DELETE FROM chat WHERE scope = ?", [.text(scope)]) }

    // MARK: Cards

    func cards(_ itemID: String) throws -> [Card] {
        try query("SELECT id, question, answer, time, known FROM cards WHERE item_id = ? ORDER BY position", [.text(itemID)]) {
            Card(id: $0.string(0), question: $0.string(1), answer: $0.string(2), time: $0.optionalDouble(3), isKnown: $0.int(4) != 0)
        }
    }

    func replaceCards(_ cards: [Card], for itemID: String) throws {
        try transaction {
            try run("DELETE FROM cards WHERE item_id = ?", [.text(itemID)])
            for (n, card) in cards.enumerated() {
                try run("INSERT INTO cards VALUES (?,?,?,?,?,?,?)", [.text(card.id), .text(itemID), .int(Int64(n)), .text(card.question), .text(card.answer),
                                                                    card.time.map(Value.real) ?? .null, .int(card.isKnown ? 1 : 0)])
            }
        }
    }

    // MARK: Costs

    func add(_ usage: Usage, for item: String, on day: Date = .now) throws {
        try run("INSERT INTO usage (item, provider, model, input, cached, output, seconds, day) VALUES (?,?,?,?,?,?,?,?)",
                [.text(item), .text(usage.provider), .text(usage.model), .int(Int64(usage.input)), .int(Int64(usage.cached)), .int(Int64(usage.output)), .real(usage.seconds), .real(day.timeIntervalSince1970)])
    }

    /// Everything there is, or what one video took.
    func usage(_ item: String? = nil) throws -> [(item: String, usage: Usage, day: Date)] {
        try query("SELECT item, provider, model, input, cached, output, seconds, day FROM usage" + (item == nil ? "" : " WHERE item = ?") + " ORDER BY id", item.map { [.text($0)] } ?? []) {
            ($0.string(0), Usage(provider: $0.string(1), model: $0.string(2), input: Int($0.int(3)), cached: Int($0.int(4)), output: Int($0.int(5)), seconds: $0.double(6)), Date(timeIntervalSince1970: $0.double(7)))
        }
    }

    /// Every picture that belongs to a video.
    func pictures() throws -> [(item: String, file: String)] { try query("SELECT item_id, file FROM frames") { ($0.string(0), $0.string(1)) } }

    /// A copy that is complete in itself, also while the library is in use.
    func copy(to url: URL) throws { try run("VACUUM INTO ?", [.text(url.path)]) }

    // MARK: Search

    private func index(_ itemID: String, _ source: SearchSource, _ entries: [(Double, String)]) throws {
        try run("DELETE FROM search WHERE item_id = ? AND source = ?", [.text(itemID), .text(source.rawValue)])
        for (time, text) in entries { try insertSearch(itemID, source, time, text) }
    }

    private func insertSearch(_ itemID: String, _ source: SearchSource, _ time: Double, _ text: String) throws {
        try run("INSERT INTO search (item_id, source, time, text) VALUES (?,?,?,?)",
                [.text(itemID), .text(source.rawValue), .real(time), .text(text)])
    }

    /// Every word must appear in the entry. Plain substring matching, because SQLite's full-text
    /// tokenizers cannot find one- and two-character Chinese words.
    func search(_ text: String, source: SearchSource?, limit: Int = 400) throws -> [SearchHit] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        var sql = "SELECT s.id, s.item_id, s.source, s.time, s.text FROM search s JOIN items i ON i.id = s.item_id WHERE "
        sql += words.map { _ in "s.text LIKE ? ESCAPE '\\'" }.joined(separator: " AND ")
        var values = words.map { word -> Value in
            let escaped = word.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
            return .text("%\(escaped)%")
        }
        if let source {
            sql += " AND s.source = ?"
            values.append(.text(source.rawValue))
        }
        sql += " ORDER BY i.added_at DESC, s.item_id, s.time LIMIT \(limit)"
        return try query(sql, values) {
            SearchHit(id: $0.int(0), itemID: $0.string(1), source: SearchSource(rawValue: $0.string(2)) ?? .note,
                      time: $0.double(3), text: $0.string(4))
        }
    }
}
