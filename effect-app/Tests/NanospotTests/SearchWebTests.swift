import XCTest
@testable import EffectSwiftUI
@testable import NanospotHost

@MainActor
final class SearchWebTests: XCTestCase {
    func testLinkDetection() {
        let table: [(String, String?)] = [
            ("https://example.com/a?b=1", "https://example.com/a?b=1"),
            ("http://intranet", "http://intranet"),
            ("example.com", "https://example.com"),
            ("Example.COM", "https://Example.COM"),
            ("example.com/path", "https://example.com/path"),
            ("example.com.", "https://example.com"),
            ("localhost:3000", "http://localhost:3000"),
            ("localhost", "http://localhost"),
            ("192.168.0.1", "http://192.168.0.1"),
            ("192.168.0.1:8080/x", "http://192.168.0.1:8080/x"),
            ("www.foo.zzz", "https://www.foo.zzz"),
            ("foo.zzz:8080", "https://foo.zzz:8080"),
            ("foo.zzz/bar", "https://foo.zzz/bar"),
            ("a b.com", nil),
            ("readme.md", nil),
            ("notes.txt", nil),
            ("foo.zzz", nil),
            ("hello", nil),
            ("localhost:0", nil),
            ("localhost:99999", nil),
            ("ftp://example.com", nil),
            ("https://", nil),
            ("1.2.3", nil),
            ("", nil),
        ]
        for (text, url) in table {
            XCTAssertEqual(WebQuery.link(in: text), url, text)
        }
    }

    func testHostDropsSchemeUserPortAndWWW() {
        XCTAssertEqual(WebQuery.host(of: "https://user@www.example.com:8443/a"), "example.com")
        XCTAssertEqual(WebQuery.host(of: "http://localhost:3000"), "localhost")
        XCTAssertNil(WebQuery.host(of: "example.com"))
    }

    func testPercentEncodingKeepsOnlyUnreservedBytes() {
        XCTAssertEqual(WebQuery.percentEncoded("AZaz09-._~"), "AZaz09-._~")
        XCTAssertEqual(WebQuery.percentEncoded("a b&c/d?e=f+g#h"), "a%20b%26c%2Fd%3Fe%3Df%2Bg%23h")
        XCTAssertEqual(WebQuery.percentEncoded("café"), "caf%C3%A9")
        XCTAssertEqual(WebQuery.url(prefix: WebQuery.googlePrefix, query: "50% off"), "https://www.google.com/search?q=50%25%20off")
    }

    func testPathLikeQueries() {
        XCTAssertTrue(WebQuery.isPathLike("/usr"))
        XCTAssertTrue(WebQuery.isPathLike("~/docs"))
        XCTAssertTrue(WebQuery.isPathLike(".config"))
        XCTAssertFalse(WebQuery.isPathLike("docs"))
        XCTAssertFalse(WebQuery.isPathLike(""))
    }

    func testFileFiltersByExtension() {
        XCTAssertEqual(SearchEngine.fileFilters("a.PDF"), [.all, .files, .pdfs])
        XCTAssertEqual(SearchEngine.fileFilters("a.heic"), [.all, .files, .images])
        XCTAssertEqual(SearchEngine.fileFilters("a.docx"), [.all, .files, .documents])
        XCTAssertEqual(SearchEngine.fileFilters("Makefile"), [.all, .files])
    }

    func testSuggestReplyParsing() {
        XCTAssertEqual(WebSuggest.parse(Data(#"["sw",["swift","switch","","swim","swiss","sweden"]]"#.utf8)),
                       ["swift", "switch", "swim", "swiss"])
        XCTAssertEqual(WebSuggest.parse(Data(#"["sw",[1,"swift",{"a":1}],{"extra":true}]"#.utf8)), ["swift"])
        XCTAssertEqual(WebSuggest.parse(Data(#"{"q":"sw"}"#.utf8)), [])
        XCTAssertEqual(WebSuggest.parse(Data("not json".utf8)), [])
    }

    func testSuggestAcceptsTwoTo256Bytes() {
        XCTAssertFalse(WebSuggest.accepts("a"))
        XCTAssertTrue(WebSuggest.accepts("ab"))
        XCTAssertTrue(WebSuggest.accepts("é"))
        XCTAssertTrue(WebSuggest.accepts(String(repeating: "a", count: 256)))
        XCTAssertFalse(WebSuggest.accepts(String(repeating: "a", count: 257)))
    }

    func testSuggestionCacheExpiresAfterFiveMinutesAndHoldsThirtyTwo() {
        var now = Date(timeIntervalSince1970: 0)
        let cache = SuggestionCache { now }
        cache.store(["swift"], for: "sw")
        now += 299
        XCTAssertEqual(cache.items(for: "sw"), ["swift"])
        now += 1
        XCTAssertNil(cache.items(for: "sw"))

        for index in 0..<33 {
            now += 1
            cache.store(["\(index)"], for: "q\(index)")
        }
        XCTAssertNil(cache.items(for: "q0"))
        XCTAssertEqual(cache.items(for: "q1"), ["1"])
        XCTAssertEqual(cache.items(for: "q32"), ["32"])
    }

    func testSuggestStreamRejectsShortQueriesAndServesCache() throws {
        let cache = SuggestionCache()
        cache.store(["swift", "switch"], for: "sw")
        let endpoint = try webService(cache: cache, session: .shared).install()

        var events: [String] = []
        let record: NativeAppService.Emit = { event in
            switch event {
            case .value(let value): events.append("\((value as? [String]) ?? [])")
            case .failure(let message): events.append("failure \(message)")
            case .end: events.append("end")
            }
        }
        _ = try endpoint.listen("suggest", ["query": "s"], record)
        _ = try endpoint.listen("suggest", ["query": "sw"], record)
        XCTAssertEqual(events, ["[]", "end", "[\"swift\", \"switch\"]", "end"])
    }
}
