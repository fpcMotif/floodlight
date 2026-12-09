import Foundation

// Every type here crosses the JavaScriptCore boundary as JSON and mirrors ui/src/contract.ts.
// Change both files together.

enum SearchFilter: String, Codable, CaseIterable, Sendable {
    case all, apps, files, folders, pdfs, images, documents
}

enum RowKind: String, Codable, Sendable { case app, file, folder, web }

/// How a web row was made. `nil` for app, file and folder rows.
enum WebFlavor: String, Codable, Sendable { case link, google, suggestion, engine }

struct ResultRow: Codable, Equatable, Sendable {
    /// Stable across keystrokes: the path for files and apps, the URL for web rows.
    let id: String
    let kind: RowKind
    let title: String
    let subtitle: String
    /// "size · modified · kind label", already formatted. Empty when unknown.
    let detail: String
    let path: String?
    let url: String?
    let web: WebFlavor?
    /// SF Symbol for rows without a file icon (web rows).
    let symbol: String?
    /// UTF-16 offset in `title` where a suggestion's bold tail starts.
    let boldFrom: Int?
    let filters: [SearchFilter]
}

struct FilterCounts: Codable, Equatable, Sendable {
    var all = 0, apps = 0, files = 0, folders = 0, pdfs = 0, images = 0, documents = 0
}

enum IndexState: String, Codable, Sendable { case ready, indexing, missing }

struct SearchRequest: Codable, Sendable {
    let query: String
    let filter: SearchFilter
    /// Web suggestions already fetched for this query, at most 4.
    let suggestions: [String]
}

struct SearchReply: Codable, Equatable, Sendable {
    let rows: [ResultRow]
    let counts: FilterCounts
    let index: IndexState
    let error: String?
}

enum RowAction: String, Codable, Sendable { case open, reveal, copy }

struct RowActionRequest: Codable, Sendable {
    let action: RowAction
    let row: ResultRow
    let query: String
}

enum HistoryScope: String, Codable, Sendable { case search, clipboard }

struct CompletionRequest: Codable, Sendable {
    let scope: HistoryScope
    let prefix: String
}

enum BoardKind: String, Codable, CaseIterable, Sendable { case all, text, files, images }

enum EntryKind: String, Codable, Sendable { case plain, link, path, color, code, file, image }

struct ClipEntry: Codable, Equatable, Sendable {
    let id: Int64
    let kind: EntryKind
    let title: String
    /// "{App} · {age} · {parent or W×H}".
    let subtitle: String
    let pinned: Bool
    let sensitive: Bool
}

struct BoardCounts: Codable, Equatable, Sendable {
    var all = 0, text = 0, files = 0, images = 0
}

struct BoardRequest: Codable, Sendable {
    let query: String
    let kind: BoardKind
}

struct BoardReply: Codable, Equatable, Sendable {
    let entries: [ClipEntry]
    let counts: BoardCounts
    /// "Paste to {App}" when a paste target and Accessibility are available, else "Copy".
    let pasteLabel: String
}

enum EntryAction: String, Codable, Sendable { case paste, copy, open, reveal, pin, delete, preview, actions }

struct EntryActionRequest: Codable, Sendable {
    let action: EntryAction
    let id: Int64
    let query: String
}

enum PanelMode: String, Codable, Sendable { case search, board }

/// Events on the shell's `presence` stream.
struct PresenceEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case summon, hidden }
    let kind: Kind
    let mode: PanelMode?
    /// Seconds a hidden session is kept (ADR 0015). 0 forgets on hide.
    let retention: Double?
}

/// Events on the shell's `keys` stream: combinations the panel's key monitor swallowed.
/// `key` is "up", "down", "return", "escape", "tab", "right", "delete", "space", a digit, or a lowercase letter.
struct KeyEvent: Codable, Equatable, Sendable {
    let key: String
    let command: Bool
    let option: Bool
    let shift: Bool
}

/// What the key monitor needs to know about the field, sent by the script through `shell.field`.
struct FieldState: Codable, Equatable, Sendable {
    let mode: PanelMode
    let empty: Bool
    let completing: Bool
}
