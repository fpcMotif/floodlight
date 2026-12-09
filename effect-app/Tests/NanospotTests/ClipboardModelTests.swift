import XCTest
@testable import NanospotHost

final class ClipboardModelTests: XCTestCase {
    func testClassificationTable() {
        let table: [(String, ClipContent)] = [
            ("/Users/me/notes.txt", .path("/Users/me/notes.txt")),
            ("~/Desktop/plan.md", .path("~/Desktop/plan.md")),
            ("file:///tmp/report.pdf", .path("/tmp/report.pdf")),
            ("/first\n/second", .plain),
            ("https://www.example.com/page?q=1", .link(domain: "example.com")),
            ("http://user@docs.host.io:8080/x", .link(domain: "docs.host.io")),
            ("  https://swift.org  ", .link(domain: "swift.org")),
            ("https://example.com and more", .plain),
            ("ftp://example.com", .plain),
            ("#fff", .color(ClipColor(hex: "#ffffff")!)),
            ("#1E90FF", .color(ClipColor(hex: "#1e90ff")!)),
            ("#11223344", .color(ClipColor(hex: "#11223344")!)),
            ("#12345", .plain),
            ("#ggg", .plain),
            ("{\"name\": \"nanospot\", \"tags\": [1, 2]}", .code(language: "JSON")),
            ("[1, 2, 3]", .code(language: "JSON")),
            ("<html><body>hi</body></html>", .code(language: "HTML")),
            ("hello world", .plain),
            ("{not json}", .plain),
        ]
        for (text, expected) in table {
            XCTAssertEqual(ClipContent.classify(text), expected, text)
        }
    }

    func testCodeGetsALanguageGuess() {
        guard case .code(let language) = ClipContent.classify("func greet() -> String {\n    return \"hi\"\n}") else {
            return XCTFail("Swift source is code")
        }
        XCTAssertFalse(language.isEmpty)
    }

    func testColorChannels() {
        let short = ClipColor(hex: "#f80")!
        XCTAssertEqual([short.red, short.green, short.blue], [255, 136, 0])
        XCTAssertNil(short.alpha)
        let long = ClipColor(hex: "#1E90FF80")!
        XCTAssertEqual([long.red, long.green, long.blue, long.alpha], [30, 144, 255, 128])
        XCTAssertEqual(ClipColor(hex: "#1E90FF")!.rgbDescription, "rgb(30, 144, 255)")
    }

    func testPasswordManagerSourcesAreSensitive() {
        let sensitive = [
            SourceApp(bundleID: "com.1password.1password", name: "1Password"),
            SourceApp(bundleID: "com.bitwarden.desktop", name: "Bitwarden"),
            SourceApp(bundleID: "com.apple.keychainaccess", name: "Keychain Access"),
            SourceApp(bundleID: "com.lastpass.LastPass", name: "LastPass"),
            SourceApp(bundleID: "com.dashlane.Dashlane", name: "Dashlane"),
            SourceApp(bundleID: "", name: "KeePassXC"),
        ]
        for source in sensitive { XCTAssertTrue(source.isSensitive, source.name) }
        XCTAssertFalse(SourceApp(bundleID: "com.apple.TextEdit", name: "TextEdit").isSensitive)
        XCTAssertFalse(SourceApp.unknown.isSensitive)
    }

    func testTitleAndSubtitle() {
        let now = 1_000_000.0
        let file = HistoryEntry(
            id: 1, kind: .file, text: "/Users/me/Documents/report.pdf", createdAt: now - 2 * 3_600,
            source: SourceApp(bundleID: "com.apple.finder", name: "Finder"), pinnedAt: nil,
            width: 0, height: 0, byteCount: 0, content: .plain, sensitive: false)
        XCTAssertEqual(file.title, "report.pdf")
        XCTAssertEqual(file.subtitle(now: now), "Finder \u{00B7} 2h \u{00B7} Documents")

        let image = HistoryEntry(
            id: 2, kind: .image, text: "PNG Image", createdAt: now - 10,
            source: SourceApp(bundleID: "com.apple.Preview", name: "Preview"), pinnedAt: nil,
            width: 640, height: 480, byteCount: 10, content: .plain, sensitive: false)
        XCTAssertEqual(image.subtitle(now: now), "Preview \u{00B7} just now \u{00B7} 640\u{00D7}480")

        let text = HistoryEntry(
            id: 3, kind: .text, text: "first line\n\n second", createdAt: now - 3 * 86_400,
            source: SourceApp(bundleID: "com.apple.TextEdit", name: "TextEdit"), pinnedAt: nil,
            width: 0, height: 0, byteCount: 0, content: .plain, sensitive: false)
        XCTAssertEqual(text.title, "first line  second")
        XCTAssertEqual(text.subtitle(now: now), "TextEdit \u{00B7} 3d")
    }

    func testBoardListEventsEncodeAsSingleKeyObjects() throws {
        let select = try JSONSerialization.jsonObject(with: JSONEncoder().encode(BoardListEvent.select(3))) as? [String: Int]
        let open = try JSONSerialization.jsonObject(with: JSONEncoder().encode(BoardListEvent.open(0))) as? [String: Int]
        XCTAssertEqual(select, ["select": 3])
        XCTAssertEqual(open, ["open": 0])
    }

    func testInspectorRowsForText() {
        let entry = HistoryEntry(
            id: 1, kind: .text, text: "#1E90FF", createdAt: Date().timeIntervalSince1970,
            source: SourceApp(bundleID: "", name: "Figma"), pinnedAt: nil,
            width: 0, height: 0, byteCount: 0, content: ClipContent.classify("#1E90FF"), sensitive: false)
        let labels = InspectorFacts.rows(for: entry).map(\.label)
        XCTAssertEqual(labels, ["Source", "Type", "RGB", "Characters", "Words", "Copied"])
    }
}
