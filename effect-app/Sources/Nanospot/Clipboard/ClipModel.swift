import Foundation

enum ClipKind: String, Sendable { case text, file, image }

struct ClipColor: Equatable, Sendable {
    let red: UInt8, green: UInt8, blue: UInt8
    let alpha: UInt8?

    /// `#RGB`, `#RRGGBB` or `#RRGGBBAA`.
    init?(hex text: String) {
        guard text.hasPrefix("#") else { return nil }
        let hex = Array(text.utf8.dropFirst())
        guard hex.allSatisfy({ Self.digit($0) != nil }) else { return nil }
        func byte(_ i: Int) -> UInt8 { Self.digit(hex[i])! << 4 | Self.digit(hex[i + 1])! }
        switch hex.count {
        case 3:
            (red, green, blue, alpha) = (Self.digit(hex[0])! * 17, Self.digit(hex[1])! * 17, Self.digit(hex[2])! * 17, nil)
        case 6: (red, green, blue, alpha) = (byte(0), byte(2), byte(4), nil)
        case 8: (red, green, blue, alpha) = (byte(0), byte(2), byte(4), byte(6))
        default: return nil
        }
    }

    private static func digit(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): c - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    var hex: String {
        let parts = [red, green, blue] + (alpha.map { [$0] } ?? [])
        return "#" + parts.map { String(format: "%02x", $0) }.joined()
    }

    var rgbDescription: String {
        if let alpha { return String(format: "rgba(%d, %d, %d, %.2f)", red, green, blue, Double(alpha) / 255) }
        return "rgb(\(red), \(green), \(blue))"
    }
}

/// What copied text holds, decided once when it is recorded.
enum ClipContent: Equatable, Sendable {
    case plain
    case link(domain: String)
    case path(String)
    case color(ClipColor)
    case code(language: String)

    static func classify(_ text: String) -> ClipContent {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains(where: \.isNewline), text.hasPrefix("file://") || text.hasPrefix("~/") || text.hasPrefix("/") {
            return .path(text.hasPrefix("file://") ? String(text.dropFirst("file://".count)) : text)
        }
        if let domain = linkDomain(trimmed) { return .link(domain: domain) }
        if let color = ClipColor(hex: trimmed) { return .color(color) }
        if let language = codeLanguage(trimmed) { return .code(language: language) }
        return .plain
    }

    /// A link's host without `www.`; nil when the text is not an http(s) link.
    static func linkDomain(_ text: String) -> String? {
        let rest: Substring
        if text.hasPrefix("https://") { rest = text.dropFirst(8) }
        else if text.hasPrefix("http://") { rest = text.dropFirst(7) }
        else { return nil }
        guard !text.contains(where: \.isWhitespace) else { return nil }
        var host = rest.prefix { !"/?#".contains($0) }
        if let at = host.lastIndex(of: "@") { host = host[host.index(after: at)...] }
        if let colon = host.firstIndex(of: ":") { host = host[..<colon] }
        if host.lowercased().hasPrefix("www.") { host = host.dropFirst(4) }
        return host.isEmpty ? nil : String(host)
    }

    private static let codeMarkers = ["func ", "struct ", "import ", "class ", "const ", "function ", "export ", "def ", "fn ", "#include "]

    static func codeLanguage(_ text: String) -> String? {
        if (text.hasPrefix("{") && text.hasSuffix("}")) || (text.hasPrefix("[") && text.hasSuffix("]")),
           (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil { return "JSON" }
        if text.hasPrefix("<!DOCTYPE") || text.hasPrefix("<html") { return "HTML" }
        if text.count > 1, text.hasPrefix("<"), text.hasSuffix(">"), text.contains("</") { return "HTML" }
        guard codeMarkers.contains(where: { text.contains($0) }) else { return nil }
        if text.contains("func ") && (text.contains("let ") || text.contains("var ") || text.contains("->")) { return "Swift" }
        if text.contains("fn ") && text.contains("let ") { return "Rust" }
        if text.contains("def ") && text.contains(":") { return "Python" }
        if text.contains("#include ") { return "C" }
        if text.contains("function ") || text.contains("const ") || text.contains("export ") { return "JavaScript" }
        return "Code"
    }

    var storedKind: String {
        switch self {
        case .plain: "plain"
        case .link: "link"
        case .path: "path"
        case .color: "color"
        case .code: "code"
        }
    }

    var storedDetail: String {
        switch self {
        case .plain: ""
        case .link(let domain): domain
        case .path(let path): path
        case .color(let color): color.hex
        case .code(let language): language
        }
    }

    init(storedKind: String, detail: String) {
        switch storedKind {
        case "link": self = .link(domain: detail)
        case "path": self = .path(detail)
        case "code": self = .code(language: detail)
        case "color": self = ClipColor(hex: detail).map(ClipContent.color) ?? .plain
        default: self = .plain
        }
    }
}

struct SourceApp: Equatable, Sendable {
    var bundleID: String
    var name: String

    static let unknown = SourceApp(bundleID: "", name: "Clipboard")

    private static let sensitiveMarkers = [
        "1password", "onepassword", "passwords", "keychain", "bitwarden", "keepass", "dashlane",
        "lastpass", "enpass", "proton.pass", "proton pass", "concealed", "sensitive",
    ]

    var isSensitive: Bool {
        Self.sensitiveMarkers.contains { bundleID.localizedCaseInsensitiveContains($0) || name.localizedCaseInsensitiveContains($0) }
    }
}

struct HistoryEntry: Equatable, Sendable {
    let id: Int64
    let kind: ClipKind
    /// The text, a file's path, or an image's name.
    let text: String
    let createdAt: Double
    let source: SourceApp
    let pinnedAt: Double?
    let width: Int
    let height: Int
    let byteCount: Int
    let content: ClipContent
    let sensitive: Bool

    var filePath: String? {
        if kind == .file { return text }
        if case .path(let path) = content { return (path as NSString).expandingTildeInPath }
        return nil
    }

    var linkURL: URL? {
        guard case .link = content else { return nil }
        return URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var entryKind: EntryKind {
        switch kind {
        case .file: return .file
        case .image: return .image
        case .text:
            switch content {
            case .plain: return .plain
            case .link: return .link
            case .path: return .path
            case .color: return .color
            case .code: return .code
            }
        }
    }

    var title: String {
        if let path = filePath {
            let name = (path as NSString).lastPathComponent
            return name.isEmpty ? text : name
        }
        if kind == .image { return text.isEmpty ? "Image" : text }
        return Self.oneLine(text)
    }

    /// "{App} · {age}", then the parent folder or the image's size.
    func subtitle(now: Double) -> String {
        let when = Self.age(seconds: now - createdAt)
        var parts = source.name == title ? [when] : [source.name, when]
        if let path = filePath {
            let parent = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            if !parent.isEmpty, parent != "/" { parts.append(parent) }
        } else if kind == .image {
            parts.append("\(width)\u{00D7}\(height)")
        }
        return parts.joined(separator: " \u{00B7} ")
    }

    func clipEntry(now: Double) -> ClipEntry {
        ClipEntry(id: id, kind: entryKind, title: title, subtitle: subtitle(now: now), pinned: pinnedAt != nil, sensitive: sensitive)
    }

    static func oneLine(_ text: String) -> String {
        var out = ""
        var inBreak = false
        for character in text {
            if out.utf8.count >= 512 { break }
            if character.isNewline {
                if !inBreak { out.append(" ") }
                inBreak = true
            } else {
                out.append(character)
                inBreak = false
            }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        return trimmed.isEmpty ? "(Empty text)" : trimmed
    }

    static func age(seconds: Double) -> String {
        let s = Int(seconds.isFinite ? min(max(seconds, 0), 1e15) : 0)
        if s < 60 { return "just now" }
        if s < 3_600 { return "\(s / 60)m" }
        if s < 86_400 { return "\(s / 3_600)h" }
        let days = s / 86_400
        if days < 30 { return "\(days)d" }
        if days / 30 < 12 { return "\(days / 30)mo" }
        return "\(days / 365)y"
    }
}

struct TextCounts: Equatable {
    let characters: Int, words: Int, lines: Int

    init(_ text: String) {
        characters = text.count
        words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        lines = text.components(separatedBy: "\n").count
    }
}

enum ClipFileType {
    private static let table: [(String, Set<String>)] = [
        ("Source Code", ["swift", "rs", "ts", "js", "py", "go", "c", "cpp", "h", "sh", "zig"]),
        ("Video", ["mp4", "mov", "m4v", "webm", "mkv", "avi", "wmv", "flv", "mpg", "mpeg"]),
        ("Image", ClipFileType.imageExtensions),
        ("JSON", ["json"]),
        ("Markdown", ["md", "markdown", "mdown", "mkdn"]),
        ("Plain Text", ["txt", "text"]),
        ("Archive", ["zip", "tar", "gz", "dmg"]),
    ]
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp", "avif", "svg", "ico", "icns"]
    static let textExtensions: Set<String> = [
        "json", "py", "swift", "js", "mjs", "cjs", "ts", "mts", "cts", "jsx", "tsx", "rs", "go", "c", "cpp", "cc", "cxx",
        "h", "hpp", "hh", "hxx", "m", "mm", "cs", "java", "kt", "kts", "rb", "php", "sh", "bash", "zsh", "fish", "sql",
        "md", "markdown", "mdown", "mkdn", "txt", "text", "log", "csv", "tsv", "rtf", "env", "ini", "conf", "cfg",
        "properties", "zig", "toml", "yaml", "yml", "xml", "html", "css",
    ]

    static func name(path: String, isDirectory: Bool) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        if isDirectory { return ext == "app" ? "Application" : "Folder" }
        if let match = table.first(where: { $0.1.contains(ext) }) { return match.0 }
        return ext.isEmpty ? "File" : ext.uppercased()
    }
}
