import CryptoKit
import Foundation
import SQLite3

struct ClipStoreError: Error, CustomStringConvertible {
    let description: String
}

/// SQLite clipboard history with full pictures on disk, one file per SHA-256.
/// Not thread-safe; the owner calls it from one thread.
final class ClipStore {
    struct Budget {
        var entries = 5_000
        var bytes = 150 * 1024 * 1024
    }

    static let searchLimit = 200
    static let window = 1_000
    static let retentionDays = 30.0

    let imagesDirectory: URL
    var budget = Budget()
    private let db: OpaquePointer

    private static let schema = """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS entries(
          id INTEGER PRIMARY KEY,
          kind TEXT NOT NULL,
          text TEXT NOT NULL,
          created_at REAL NOT NULL,
          source TEXT NOT NULL DEFAULT '',
          source_name TEXT NOT NULL DEFAULT 'Clipboard',
          pinned_at REAL,
          width INTEGER NOT NULL DEFAULT 0,
          height INTEGER NOT NULL DEFAULT 0,
          byte_count INTEGER NOT NULL DEFAULT 0,
          hash BLOB,
          thumbnail BLOB,
          content_kind TEXT NOT NULL DEFAULT 'plain',
          content_detail TEXT NOT NULL DEFAULT '',
          sensitive INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX IF NOT EXISTS entries_created ON entries(created_at DESC);
        CREATE INDEX IF NOT EXISTS entries_board ON entries(pinned_at IS NULL, pinned_at, created_at DESC);
        CREATE INDEX IF NOT EXISTS entries_hash ON entries(hash);
        """
    private static let columns = "id, kind, text, created_at, source, source_name, pinned_at, width, height, byte_count, content_kind, content_detail, sensitive"
    private static let activeWhere = "(pinned_at IS NOT NULL OR id IN (SELECT id FROM entries WHERE pinned_at IS NULL ORDER BY created_at DESC, id DESC LIMIT \(window)))"
    private static let boardOrder = " ORDER BY pinned_at IS NULL, pinned_at, created_at DESC, id DESC"
    private static let storedBytes = """
        SELECT coalesce((SELECT sum(length(CAST(text AS BLOB)) + coalesce(length(thumbnail), 0)) FROM entries), 0)
          + coalesce((SELECT sum(b) FROM (SELECT max(byte_count) AS b FROM entries WHERE kind = 'image' GROUP BY hash)), 0)
        """

    /// `path` may be `:memory:`; pictures still go to `imagesDirectory`.
    init(path: String, imagesDirectory: URL) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw ClipStoreError(description: "cannot open \(path)")
        }
        db = handle
        self.imagesDirectory = imagesDirectory
        sqlite3_busy_timeout(db, 2_000)
        guard sqlite3_create_function_v2(db, "ns_match", 5, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, _, argv in
            guard let argv else { return sqlite3_result_int(context, 0) }
            func text(_ i: Int) -> String { sqlite3_value_text(argv[i]).map { String(cString: $0) } ?? "" }
            let kind = text(1)
            let width = Int(sqlite3_value_int64(argv[2])), height = Int(sqlite3_value_int64(argv[3]))
            let hit = ClipStore.matches(text: text(0), isImage: kind == "image", width: width, height: height, query: text(4))
            sqlite3_result_int(context, hit ? 1 : 0)
        }, nil, nil, nil) == SQLITE_OK, sqlite3_exec(db, Self.schema, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close_v2(db)
            throw ClipStoreError(description: "cannot prepare \(path)")
        }
        try? FileManager.default.createDirectory(at: imagesDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    deinit { sqlite3_close_v2(db) }

    /// Every whitespace-separated term of `query` appears in the text, case- and diacritic-insensitively.
    /// An image also matches on its `W×H`.
    static func matches(text: String, isImage: Bool, width: Int, height: Int, query: String) -> Bool {
        let haystack = isImage ? "\(text) \(width)\u{00D7}\(height)" : text
        return query.split(whereSeparator: \.isWhitespace).allSatisfy {
            haystack.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    /// Records a copy from `source`. True when any of it was stored; a repeat of the newest entry is not.
    @discardableResult
    func capture(_ captures: [ClipCapture], source: SourceApp, now: Double) throws -> Bool {
        guard !captures.isEmpty else { return false }
        try run("BEGIN IMMEDIATE")
        var stored = false
        var released: Set<Data> = []
        do {
            for capture in captures { stored = try add(capture, source: source, now: now) || stored }
            if stored { released = try keepWithinBudget() }
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        releaseFiles(released)
        return stored
    }

    private func add(_ capture: ClipCapture, source: SourceApp, now: Double) throws -> Bool {
        let kind: ClipKind, text: String
        var image: ClipCapture.CapturedImage?
        var hash: Data?
        switch capture {
        case .text(let value): (kind, text) = (.text, value)
        case .file(let path): (kind, text) = (.file, path)
        case .image(let captured):
            (kind, text, image) = (.image, captured.name, captured)
            hash = Data(SHA256.hash(data: captured.png))
        }
        if repeatsNewest(kind: kind, text: text, hash: hash) { return false }
        if let image, let hash { try writeImage(image.png, hash: hash) }
        let content = kind == .text ? ClipContent.classify(text) : .plain
        try run("""
            INSERT INTO entries(kind, text, created_at, source, source_name, width, height, byte_count, hash, thumbnail, content_kind, content_detail, sensitive)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
            """, kind.rawValue, text, now, source.bundleID, source.name, image?.width ?? 0, image?.height ?? 0,
            image?.png.count ?? 0, hash, image?.thumbnail, content.storedKind, content.storedDetail, source.isSensitive)
        return true
    }

    private func repeatsNewest(kind: ClipKind, text: String, hash: Data?) -> Bool {
        let newest = rows("SELECT kind, text, hash FROM entries WHERE pinned_at IS NULL ORDER BY created_at DESC, id DESC LIMIT 1") {
            ($0.text(0), $0.text(1), $0.blob(2))
        }.first ?? rows("SELECT kind, text, hash FROM entries ORDER BY created_at DESC, id DESC LIMIT 1") {
            ($0.text(0), $0.text(1), $0.blob(2))
        }.first
        guard let newest, newest.0 == kind.rawValue else { return false }
        if let hash { return newest.2 == hash }
        return newest.1 == text
    }

    func togglePin(_ id: Int64, now: Double) throws {
        try run("UPDATE entries SET pinned_at = CASE WHEN pinned_at IS NULL THEN ? ELSE NULL END WHERE id = ?", now, id)
    }

    func delete(_ id: Int64) throws {
        releaseFiles(try removeWhere("id = ?", id))
    }

    /// Drops unpinned entries older than `days`, then keeps the rest within budget. Pinned ones stay.
    func prune(now: Double, days: Double = ClipStore.retentionDays) throws {
        try run("BEGIN IMMEDIATE")
        var released: Set<Data>
        do {
            released = try removeWhere("pinned_at IS NULL AND created_at < ?", now - days * 86_400)
            released.formUnion(try keepWithinBudget())
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        releaseFiles(released)
    }

    private func removeWhere(_ condition: String, _ args: SQLValue?...) throws -> Set<Data> {
        let hashes = Set(rows("SELECT DISTINCT hash FROM entries WHERE (\(condition)) AND hash IS NOT NULL", args) { $0.blob(0) }.compactMap { $0 })
        try run("DELETE FROM entries WHERE \(condition)", args)
        return hashes
    }

    /// The entry cap, then the byte budget: oldest unpinned pictures go first. The newest row is the copy
    /// just stored, and it stays even when pinned bytes alone exceed the budget.
    private func keepWithinBudget() throws -> Set<Data> {
        var released: Set<Data> = []
        if (int("SELECT count(*) FROM entries WHERE pinned_at IS NULL") ?? 0) > budget.entries {
            released = try removeWhere(
                "pinned_at IS NULL AND id NOT IN (SELECT id FROM entries WHERE pinned_at IS NULL ORDER BY created_at DESC, id DESC LIMIT ?)",
                budget.entries)
        }
        var evictions = 0
        while (int(Self.storedBytes) ?? 0) > budget.bytes, evictions < budget.entries + 1_024 {
            guard let id = int("""
                SELECT id FROM entries WHERE pinned_at IS NULL AND id != (SELECT max(id) FROM entries)
                ORDER BY kind != 'image', created_at, id LIMIT 1
                """) else { break }
            released.formUnion(try removeWhere("id = ?", Int64(id)))
            evictions += 1
        }
        return released
    }

    private func releaseFiles(_ hashes: Set<Data>) {
        for hash in hashes where int("SELECT 1 FROM entries WHERE hash = ? LIMIT 1", hash) == nil {
            try? FileManager.default.removeItem(at: imageURL(hash))
        }
    }

    private func imageURL(_ hash: Data) -> URL {
        imagesDirectory.appendingPathComponent(hash.map { String(format: "%02x", $0) }.joined() + ".png")
    }

    private func writeImage(_ png: Data, hash: Data) throws {
        let url = imageURL(hash)
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try png.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Pinned first by pin time, then newest first. An empty query lists every pinned entry and the
    /// 1,000 newest others; a query lists at most 200 matches. Counts ignore `kind`.
    func list(query: String, kind: BoardKind) -> (entries: [HistoryEntry], counts: BoardCounts) {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let scope = trimmed.isEmpty ? Self.activeWhere : "ns_match(text, kind, width, height, ?) != 0"
        let args: [SQLValue?] = trimmed.isEmpty ? [] : [trimmed]
        let filter: String
        switch kind {
        case .all: filter = ""
        case .text: filter = " AND kind = 'text'"
        case .files: filter = " AND kind = 'file'"
        case .images: filter = " AND kind = 'image'"
        }
        let limit = trimmed.isEmpty ? "" : " LIMIT \(Self.searchLimit)"
        let entries = rows("SELECT \(Self.columns) FROM entries WHERE \(scope)\(filter)\(Self.boardOrder)\(limit)", args, Self.entry)
        var counts = BoardCounts()
        for (kind, count) in rows("SELECT kind, count(*) FROM entries WHERE \(scope) GROUP BY kind", args, { ($0.text(0), $0.int(1)) }) {
            switch ClipKind(rawValue: kind) {
            case .file: counts.files += count
            case .image: counts.images += count
            default: counts.text += count
            }
        }
        counts.all = counts.text + counts.files + counts.images
        return (entries, counts)
    }

    func entry(_ id: Int64) -> HistoryEntry? {
        rows("SELECT \(Self.columns) FROM entries WHERE id = ?", [id], Self.entry).first
    }

    var newestID: Int64? {
        int("SELECT id FROM entries ORDER BY created_at DESC, id DESC LIMIT 1").map(Int64.init)
    }

    var count: Int { int("SELECT count(*) FROM entries") ?? 0 }

    func imageData(_ id: Int64) -> Data? {
        guard let hash = rows("SELECT hash FROM entries WHERE id = ? AND kind = 'image'", [id], { $0.blob(0) }).first ?? nil else { return nil }
        return try? Data(contentsOf: imageURL(hash))
    }

    func imageFileExists(_ id: Int64) -> Bool {
        guard let hash = rows("SELECT hash FROM entries WHERE id = ?", [id], { $0.blob(0) }).first ?? nil else { return false }
        return FileManager.default.fileExists(atPath: imageURL(hash).path)
    }

    func thumbnail(_ id: Int64) -> Data? {
        rows("SELECT thumbnail FROM entries WHERE id = ?", [id], { $0.blob(0) }).first ?? nil
    }

    private static func entry(_ row: Row) -> HistoryEntry {
        HistoryEntry(
            id: row.int64(0), kind: ClipKind(rawValue: row.text(1)) ?? .text, text: row.text(2), createdAt: row.double(3),
            source: SourceApp(bundleID: row.text(4), name: row.text(5)), pinnedAt: row.isNull(6) ? nil : row.double(6),
            width: row.int(7), height: row.int(8), byteCount: row.int(9),
            content: ClipContent(storedKind: row.text(10), detail: row.text(11)), sensitive: row.int(12) != 0)
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    struct Row {
        let statement: OpaquePointer
        func isNull(_ i: Int32) -> Bool { sqlite3_column_type(statement, i) == SQLITE_NULL }
        func int64(_ i: Int32) -> Int64 { sqlite3_column_int64(statement, i) }
        func int(_ i: Int32) -> Int { Int(sqlite3_column_int64(statement, i)) }
        func double(_ i: Int32) -> Double { sqlite3_column_double(statement, i) }
        func text(_ i: Int32) -> String { sqlite3_column_text(statement, i).map { String(cString: $0) } ?? "" }
        func blob(_ i: Int32) -> Data? {
            guard let bytes = sqlite3_column_blob(statement, i) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, i)))
        }
    }

    private func prepare(_ sql: String, _ args: [SQLValue?]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ClipStoreError(description: String(cString: sqlite3_errmsg(db)))
        }
        for (offset, value) in args.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case nil: sqlite3_bind_null(statement, index)
            case let value as String: sqlite3_bind_text(statement, index, value, -1, Self.transient)
            case let value as Double: sqlite3_bind_double(statement, index, value)
            case let value as Int: sqlite3_bind_int64(statement, index, Int64(value))
            case let value as Int64: sqlite3_bind_int64(statement, index, value)
            case let value as Bool: sqlite3_bind_int64(statement, index, value ? 1 : 0)
            case let value as Data:
                _ = value.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), Self.transient) }
            default: sqlite3_bind_null(statement, index)
            }
        }
        return statement
    }

    private func run(_ sql: String, _ args: SQLValue?...) throws { try run(sql, args) }

    private func run(_ sql: String, _ args: [SQLValue?]) throws {
        let statement = try prepare(sql, args)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw ClipStoreError(description: String(cString: sqlite3_errmsg(db))) }
    }

    private func rows<T>(_ sql: String, _ args: [SQLValue?] = [], _ read: (Row) -> T) -> [T] {
        guard let statement = try? prepare(sql, args) else { return [] }
        defer { sqlite3_finalize(statement) }
        var out: [T] = []
        while sqlite3_step(statement) == SQLITE_ROW { out.append(read(Row(statement: statement))) }
        return out
    }

    private func int(_ sql: String, _ args: SQLValue?...) -> Int? {
        rows(sql, args) { $0.isNull(0) ? nil : $0.int(0) }.first ?? nil
    }
}

protocol SQLValue {}
extension String: SQLValue {}
extension Double: SQLValue {}
extension Int: SQLValue {}
extension Int64: SQLValue {}
extension Bool: SQLValue {}
extension Data: SQLValue {}
