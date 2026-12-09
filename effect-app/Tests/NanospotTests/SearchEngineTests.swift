import XCTest
@testable import EffectSwiftUI
@testable import NanospotHost

@MainActor
final class SearchEngineTests: XCTestCase {
    private var base: URL!
    private var appsFolder: URL { base.appendingPathComponent("Apps") }
    private var home: URL { base.appendingPathComponent("Home") }
    private var support: URL { base.appendingPathComponent("Support") }

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("search-\(UUID().uuidString)")
        for folder in [appsFolder, home, support] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: base)
    }

    private func app(_ name: String, bundleName: String? = nil) throws {
        let contents = appsFolder.appendingPathComponent("\(name).app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        if let bundleName {
            let info: NSDictionary = ["CFBundleName": bundleName]
            try info.write(to: contents.appendingPathComponent("Info.plist"))
        }
    }

    private func file(_ relative: String) throws {
        let url = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8)))
    }

    private func folder(_ relative: String) throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(relative), withIntermediateDirectories: true)
    }

    private func engine(indexed: Bool = true, usage: UsageLog? = nil, hide: @escaping @MainActor () -> Void = {}) throws -> SearchEngine {
        let usage = usage ?? UsageLog(file: nil)
        if indexed { try FileIndex.build(root: home.path, into: support.appendingPathComponent("names.flix").path) }
        return SearchEngine(usage: usage, supportDirectory: support, hide: hide, appFolders: [appsFolder], root: home.path)
    }

    private func search(_ engine: SearchEngine, _ query: String, filter: SearchFilter = .all, suggestions: [String] = []) -> SearchReply {
        engine.search(SearchRequest(query: query, filter: filter, suggestions: suggestions))
    }

    func testAppThatStartsWithQueryOutranksFolderNamedExactlyQuery() throws {
        try app("Calendar")
        try folder("cal")
        let rows = search(try engine(), "cal").rows
        XCTAssertEqual(rows.prefix(2).map(\.title), ["Calendar", "cal"])
        XCTAssertEqual(rows.first?.kind, .app)
        XCTAssertEqual(rows.first?.detail, "Application")
        XCTAssertEqual(rows.first?.filters, [.all, .apps])
        XCTAssertEqual(rows[1].kind, .folder)
        XCTAssertEqual(rows[1].detail, "Folder")
        XCTAssertEqual(rows[1].filters, [.all, .folders])
    }

    func testAppBonusBreaksAnEqualNameMatchWithAFolder() throws {
        try app("Reports")
        try folder("report")
        let rows = search(try engine(), "port").rows
        XCTAssertEqual(rows.prefix(2).map(\.kind), [.app, .folder])
    }

    func testEqualScoresRankShorterTitleThenInsertionOrder() throws {
        for name in ["Abc Toolkit", "Abc Two", "Abc One", "Abc Tool"] { try app(name) }
        let rows = search(try engine(indexed: false), "abc").rows.filter { $0.kind == .app }
        XCTAssertEqual(rows.map(\.title), ["Abc One", "Abc Two", "Abc Tool", "Abc Toolkit"])
    }

    func testRenamedAppMatchesItsBundleName() throws {
        try app("Chrome Canary", bundleName: "Google Chrome Canary")
        let rows = search(try engine(indexed: false), "google").rows
        XCTAssertEqual(rows.first?.title, "Chrome Canary")
        XCTAssertEqual(rows.first?.path, appsFolder.appendingPathComponent("Chrome Canary.app").path)
        XCTAssertEqual(rows.first?.subtitle, appsFolder.path)
    }

    func testCatalogTakesOnlyAppDirectoriesDirectlyInsideAndDirectorySymlinks() throws {
        try app("Direct")
        let elsewhere = base.appendingPathComponent("Elsewhere/Target.app")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: appsFolder.appendingPathComponent("Linked.app"), withDestinationURL: elsewhere)
        let plainFile = base.appendingPathComponent("plain")
        FileManager.default.createFile(atPath: plainFile.path, contents: Data())
        try FileManager.default.createSymbolicLink(at: appsFolder.appendingPathComponent("ToFile.app"), withDestinationURL: plainFile)
        FileManager.default.createFile(atPath: appsFolder.appendingPathComponent("Flat.app").path, contents: Data())
        try FileManager.default.createDirectory(at: appsFolder.appendingPathComponent("Nested/Inner.app"), withIntermediateDirectories: true)

        XCTAssertEqual(AppCatalog.scan([appsFolder]).map(\.title), ["Direct", "Linked"])
    }

    func testFilesInsideAppBundlesAreDropped() throws {
        try file("Tools/Widget.app/Contents/widget.txt")
        try file("Notes/widget.md")
        let rows = search(try engine(), "widget").rows.filter { $0.kind != .web }
        XCTAssertEqual(rows.map(\.title), ["widget.md"])
        XCTAssertEqual(rows.first?.subtitle, "Notes/widget.md")
        XCTAssertEqual(rows.first?.filters, [.all, .files, .documents])
        XCTAssertTrue(rows.first?.detail.contains(" · ") == true)
    }

    func testBaseRowsStopAtEightyWithGoogleLast() throws {
        for index in 0..<100 { try app(String(format: "Item%03d", index)) }
        let rows = search(try engine(indexed: false), "item").rows
        let base = rows.prefix { $0.web != .engine }
        XCTAssertEqual(base.count, 80)
        XCTAssertEqual(base.last?.web, .google)
        XCTAssertEqual(rows.count, 83)
    }

    func testWebRowsFollowGoogleInOrder() throws {
        let rows = search(try engine(indexed: false), "swi", suggestions: ["Swift UI", "taylor swift", "", "swim", "swiss"]).rows
        XCTAssertEqual(rows.map(\.title), ["Google", "Swift UI", "taylor swift", "swim", "swiss", "YouTube", "X", "Grok"])
        XCTAssertEqual(rows.map(\.web), [.google, .suggestion, .suggestion, .suggestion, .suggestion, .engine, .engine, .engine])
        XCTAssertEqual(rows[0].url, "https://www.google.com/search?q=swi")
        XCTAssertEqual(rows[1].url, "https://www.google.com/search?q=Swift%20UI")
        XCTAssertEqual(rows[1].subtitle, "google.com")
        XCTAssertEqual(rows[5].url, "https://www.youtube.com/results?search_query=swi")
        XCTAssertEqual(rows[6].url, "https://x.com/search?f=live&q=swi")
        XCTAssertEqual(rows[7].url, "https://grok.com/?q=swi")
        XCTAssertTrue(rows.allSatisfy { $0.filters == [.all] && $0.id == $0.url && $0.path == nil })
    }

    func testSuggestionBoldStartsAfterTheSharedPrefix() throws {
        let rows = search(try engine(indexed: false), "swi", suggestions: ["Swift UI", "taylor swift"]).rows
        XCTAssertEqual(rows.filter { $0.web == .suggestion }.map(\.boldFrom), [3, 0])
        XCTAssertEqual(SearchEngine.sharedPrefixLength("😀 party", "😀 p"), 4)
        XCTAssertEqual(SearchEngine.sharedPrefixLength("écoute", "É"), 1)
    }

    func testLinksAndPathsGetNoEngineRows() throws {
        let engine = try engine(indexed: false)
        for query in ["example.com", "localhost:3000", "~/docs", "/usr", "./build"] {
            XCTAssertFalse(search(engine, query).rows.contains { $0.web == .engine }, query)
        }
        XCTAssertTrue(search(engine, "hello").rows.contains { $0.web == .engine })
    }

    func testLinkRowComesFirstUnlessAnExactTitleMatches() throws {
        try file("Projects/todo.io")
        let engine = try engine()
        let linkFirst = search(engine, "example.com/path").rows
        XCTAssertEqual(linkFirst.first?.web, .link)
        XCTAssertEqual(linkFirst.first?.title, "Open example.com")
        XCTAssertEqual(linkFirst.first?.url, "https://example.com/path")
        XCTAssertEqual(linkFirst.last?.web, .google)

        let exactFirst = search(engine, "todo.io").rows
        XCTAssertEqual(exactFirst.prefix(2).map(\.title), ["todo.io", "Open todo.io"])
        XCTAssertEqual(exactFirst[1].web, .link)
    }

    func testRequestedFilterWithoutMatchesFallsBackToAll() throws {
        try file("Docs/plan.pdf")
        try file("Docs/plan.txt")
        let engine = try engine()
        let all = search(engine, "plan")
        XCTAssertEqual(all.counts.pdfs, 1)
        XCTAssertEqual(all.counts.documents, 1)
        XCTAssertEqual(all.counts.images, 0)
        XCTAssertEqual(all.counts.files, 2)
        XCTAssertEqual(all.counts.all, all.rows.count)

        XCTAssertEqual(search(engine, "plan", filter: .pdfs).rows.map(\.title), ["plan.pdf"])
        XCTAssertEqual(search(engine, "plan", filter: .images).rows, all.rows)
        XCTAssertEqual(search(engine, "plan", filter: .apps).rows, all.rows)
    }

    func testEmptyQueryHasNoRows() throws {
        let reply = search(try engine(indexed: false), "   ")
        XCTAssertEqual(reply.rows, [])
        XCTAssertEqual(reply.counts, FilterCounts())
    }

    func testMissingIndexReportsMissingThenRebuildsToReady() async throws {
        try file("Music/blue.flac")
        let engine = try engine(indexed: false)
        XCTAssertEqual(engine.indexState, .missing)
        XCTAssertEqual(search(engine, "blue").index, .missing)

        var states: [IndexState] = []
        let ready = expectation(description: "ready")
        ready.expectedFulfillmentCount = 2
        let cancel = engine.observeIndex { state in
            states.append(state)
            if state == .ready { ready.fulfill() }
        }
        engine.rebuildIndex()
        engine.rebuildIndex()
        engine.rebuildIndex()
        XCTAssertEqual(engine.indexState, .indexing)
        await fulfillment(of: [ready], timeout: 10)
        cancel()

        XCTAssertEqual(states, [.indexing, .ready, .indexing, .ready])
        XCTAssertTrue(search(engine, "blue").rows.contains { $0.title == "blue.flac" })
    }

    func testSuggestedListsMostOpenedAppsStillInTheCatalog() throws {
        for name in ["Mail", "Maps", "Music"] { try app(name) }
        let usage = UsageLog(file: nil)
        usage.recordAppOpen(path: "/Gone/Old.app")
        usage.recordAppOpen(path: appsFolder.appendingPathComponent("Maps.app").path)
        usage.recordAppOpen(path: appsFolder.appendingPathComponent("Maps.app").path)
        usage.recordAppOpen(path: appsFolder.appendingPathComponent("Mail.app").path)
        let rows = try engine(indexed: false, usage: usage).suggested()
        XCTAssertEqual(rows.map(\.title), ["Maps", "Mail"])
        XCTAssertEqual(rows.first?.kind, .app)
    }

    func testActHidesThenRecordsTheQuery() throws {
        let usage = UsageLog(file: nil)
        var hidden = 0
        let engine = try engine(indexed: false, usage: usage) { hidden += 1 }
        let row = search(engine, "weather").rows[0]
        engine.act(RowActionRequest(action: .reveal, row: row, query: "weather"))
        XCTAssertEqual(hidden, 1)
        XCTAssertEqual(usage.completion(for: "wea", scope: .search), "weather")
    }

    func testSearchServiceRoundTripsJSON() throws {
        try app("Calendar")
        let usage = UsageLog(file: nil)
        usage.recordQuery("calendar", scope: .search)
        let endpoint = try searchService(engine: engine(indexed: false, usage: usage), usage: usage).install()

        let reply = try endpoint.call("search", ["query": "cal", "filter": "apps", "suggestions": []]) as? [String: Any]
        let rows = reply?["rows"] as? [[String: Any]]
        XCTAssertEqual(rows?.first?["title"] as? String, "Calendar")
        XCTAssertEqual(reply?["index"] as? String, "missing")
        XCTAssertEqual(try endpoint.call("completion", ["scope": "search", "prefix": "ca"]) as? String, "calendar")
        XCTAssertTrue(try endpoint.call("clearHistory", NSNull()) is NSNull)
        XCTAssertTrue(try endpoint.call("completion", ["scope": "search", "prefix": "ca"]) is NSNull)

        var states: [String] = []
        let cancel = try endpoint.listen("index", NSNull()) { event in
            if case .value(let state) = event, let state = state as? String { states.append(state) }
        }
        cancel()
        XCTAssertEqual(states, ["missing"])
    }
}
