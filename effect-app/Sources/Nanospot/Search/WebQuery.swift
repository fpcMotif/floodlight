import Foundation

struct WebEngine: Sendable {
    let title: String
    let host: String
    let urlPrefix: String
}

enum WebQuery {
    static let googlePrefix = "https://www.google.com/search?q="
    static let suggestPrefix = "https://suggestqueries.google.com/complete/search?client=firefox&q="
    static let engines = [
        WebEngine(title: "YouTube", host: "youtube.com", urlPrefix: "https://www.youtube.com/results?search_query="),
        WebEngine(title: "X", host: "x.com", urlPrefix: "https://x.com/search?f=live&q="),
        WebEngine(title: "Grok", host: "grok.com", urlPrefix: "https://grok.com/?q="),
    ]

    static let tlds: Set<String> = [
        "com", "org", "net", "edu", "gov", "mil", "int", "io", "co", "ai", "dev", "me", "gg",
        "xyz", "tv", "fm", "am", "to", "ly", "uk", "de", "fr", "jp", "cn", "au", "ca",
        "ch", "nl", "se", "no", "dk", "fi", "es", "pt", "it", "is", "at", "be", "us",
        "eu", "kr", "tw", "hk", "sg", "nz", "ie", "ru", "ua", "cz", "sk", "hu", "ro",
        "bg", "gr", "tr", "il", "za", "mx", "ar", "cl", "pe", "tech", "site", "online", "blog",
        "biz", "design", "studio", "cloud", "page", "live", "work", "world", "space", "fun", "club", "team", "zone",
        "chat", "social", "media", "games", "lol", "wtf", "fyi", "run", "build", "tools", "wiki", "systems", "security",
        "finance", "money", "bank", "law", "health", "care", "bio", "science", "math", "art", "book", "books",
    ]

    static func url(prefix: String, query: String) -> String {
        prefix + percentEncoded(query)
    }

    /// Every byte outside `[A-Za-z0-9-._~]` becomes `%XX` with uppercase hex.
    static func percentEncoded(_ text: String) -> String {
        var out = ""
        for byte in text.utf8 {
            if isAlphanumeric(byte) || "-._~".utf8.contains(byte) {
                out.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    /// The URL to open when `text` reads as a link, or nil. Text containing whitespace is never a link.
    static func link(in text: String) -> String? {
        var trimmed = Substring(text.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n")))
        while let last = trimmed.last, ".,;)".contains(last) { trimmed.removeLast() }
        let candidate = String(trimmed)
        guard !candidate.isEmpty, !candidate.contains(where: { " \t\r\n".contains($0) }) else { return nil }
        for scheme in ["https://", "http://"] where candidate.hasPrefix(scheme) {
            return host(of: candidate) == nil ? nil : candidate
        }
        guard !candidate.contains("://") else { return nil }
        let hostPort = candidate.prefix { !"/?#".contains($0) }
        let hasPath = hostPort.count < candidate.count
        let colon = hostPort.firstIndex(of: ":")
        let host = colon.map { hostPort[..<$0] } ?? hostPort
        if let colon, !isValidPort(hostPort[hostPort.index(after: colon)...]) { return nil }
        if host.lowercased() == "localhost" || isIPv4(host) { return "http://" + candidate }
        guard let tld = lastLabel(host) else { return nil }
        let www = host.lowercased().hasPrefix("www.") && host.dropFirst(4).contains(".")
        guard www || colon != nil || hasPath || tlds.contains(tld.lowercased()) else { return nil }
        return "https://" + candidate
    }

    /// The host of an http(s) URL without user info, port or a leading "www.".
    static func host(of url: String) -> String? {
        let rest: Substring
        if url.hasPrefix("https://") { rest = url.dropFirst(8) }
        else if url.hasPrefix("http://") { rest = url.dropFirst(7) }
        else { return nil }
        guard !url.contains(where: { " \t\r\n".contains($0) }) else { return nil }
        var host = rest.prefix { !"/?#".contains($0) }
        if let at = host.lastIndex(of: "@") { host = host[host.index(after: at)...] }
        if let colon = host.firstIndex(of: ":") { host = host[..<colon] }
        if host.lowercased().hasPrefix("www.") { host = host.dropFirst(4) }
        return host.isEmpty ? nil : String(host)
    }

    /// Queries that name a place on disk are not web searches.
    static func isPathLike(_ query: String) -> Bool {
        guard let first = query.first else { return false }
        return first == "/" || first == "~" || first == "."
    }

    private static func isValidPort(_ port: Substring) -> Bool {
        guard (1...5).contains(port.count), port.allSatisfy(\.isASCII), let value = Int(port) else { return false }
        return value > 0 && value <= 65_535
    }

    private static func isIPv4(_ host: Substring) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            (1...3).contains(part.count) && part.allSatisfy { $0.isASCII && $0.isNumber } && (Int(part) ?? 256) <= 255
        }
    }

    private static func lastLabel(_ host: Substring) -> Substring? {
        guard host.contains(".") else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        for label in labels {
            guard (1...63).contains(label.count), label.first != "-", label.last != "-",
                  label.utf8.allSatisfy({ isAlphanumeric($0) || $0 == UInt8(ascii: "-") }) else { return nil }
        }
        guard let last = labels.last, last.count >= 2,
              last.utf8.allSatisfy({ isAlphanumeric($0) && !(48...57).contains($0) }) else { return nil }
        return last
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
}
