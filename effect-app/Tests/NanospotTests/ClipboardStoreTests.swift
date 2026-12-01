import XCTest
@testable import NanospotHost

final class ClipboardStoreTests: XCTestCase {
    private var images: URL!
    private var store: ClipStore!
    private let app = SourceApp(bundleID: "com.apple.TextEdit", name: "TextEdit")
    private let day = 86_400.0

    override func setUpWithError() throws {
        images = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = try ClipStore(path: ":memory:", imagesDirectory: images)
    }

    override func tearDown() {
        store = nil
        try? FileManager.default.removeItem(at: images)
    }

    @discardableResult
    private func add(_ capture: ClipCapture, at time: Double, from source: SourceApp? = nil) -> Bool {
        try! store.capture([capture], source: source ?? app, now: time)
    }

    private func image(_ seed: UInt8, bytes: Int = 1_000) -> ClipCapture {
        .image(.init(name: "PNG Image", png: Data(repeating: seed, count: bytes), thumbnail: Data(), width: 4, height: 3))
    }

    private func titles(_ query: String = "", _ kind: BoardKind = .all) -> [String] {
        store.list(query: query, kind: kind).entries.map(\.title)
    }

    private func id(of title: String) -> Int64 {
        store.list(query: "", kind: .all).entries.first { $0.title == title }!.id
    }

    func testIdenticalCopyOfNewestIsNotStoredAgain() {
        XCTAssertTrue(add(.text("a"), at: 1))
        XCTAssertFalse(add(.text("a"), at: 2))
        XCTAssertTrue(add(.text("b"), at: 3))
        XCTAssertTrue(add(.text("a"), at: 4))
        XCTAssertEqual(titles(), ["a", "b", "a"])
        XCTAssertTrue(add(image(1), at: 5))
        XCTAssertFalse(add(image(1), at: 6))
        XCTAssertTrue(add(.file("/tmp/a"), at: 7))
        XCTAssertTrue(add(.text("/tmp/a"), at: 8))
    }

    func testRepeatCheckUsesNewestUnpinnedEntry() throws {
        add(.text("x"), at: 1)
        add(.text("y"), at: 2)
        try store.togglePin(id(of: "y"), now: 3)
        XCTAssertTrue(add(.text("y"), at: 4))
        XCTAssertEqual(store.count, 3)
    }

    func testRepeatCheckFallsBackToNewestOverallWhenAllArePinned() throws {
        add(.text("p"), at: 1)
        try store.togglePin(id(of: "p"), now: 2)
        XCTAssertFalse(add(.text("p"), at: 3))
        XCTAssertEqual(store.count, 1)
    }

    func testPinnedFirstByPinTimeThenNewestFirst() throws {
        for (offset, text) in ["a", "b", "c", "d"].enumerated() { add(.text(text), at: Double(offset + 1)) }
        try store.togglePin(id(of: "c"), now: 10)
        try store.togglePin(id(of: "a"), now: 11)
        XCTAssertEqual(titles(), ["c", "a", "d", "b"])
        try store.togglePin(id(of: "c"), now: 12)
        XCTAssertEqual(titles(), ["a", "d", "c", "b"])
    }

    func testEntryCapKeepsNewestUnpinnedAndAllPinned() throws {
        store.budget.entries = 3
        add(.text("e1"), at: 1)
        try store.togglePin(id(of: "e1"), now: 2)
        for i in 2...6 { add(.text("e\(i)"), at: Double(i + 1)) }
        XCTAssertEqual(titles(), ["e1", "e6", "e5", "e4"])
    }

    func testByteBudgetEvictsOldestUnpinnedImageFirst() throws {
        store.budget.bytes = 2_500
        add(.text("old text"), at: 1)
        add(image(1), at: 2)
        let first = try XCTUnwrap(store.newestID)
        add(image(2), at: 3)
        XCTAssertEqual(store.count, 3)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: images.path).count, 2)
        add(image(3), at: 4)
        let left = store.list(query: "", kind: .all).entries
        XCTAssertEqual(left.map(\.title), ["PNG Image", "PNG Image", "old text"])
        XCTAssertFalse(left.contains { $0.id == first })
        XCTAssertNil(store.imageData(first))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: images.path).count, 2)
    }

    func testPruneDropsUnpinnedOlderThanThirtyDays() throws {
        let now = 100 * day
        add(.text("old pinned"), at: now - 40 * day)
        try store.togglePin(id(of: "old pinned"), now: now - 40 * day)
        add(.text("old"), at: now - 31 * day)
        add(.text("recent"), at: now - 29 * day)
        try store.prune(now: now)
        XCTAssertEqual(titles(), ["old pinned", "recent"])
    }

    func testCountsPerBoardKindIgnoreTheKindFilter() throws {
        add(.text("hello"), at: 1)
        add(.text("https://example.com"), at: 2)
        add(.text("#fff"), at: 3)
        add(.text("/Users/me/a.txt"), at: 4)
        add(.text("struct Point { let x: Int }"), at: 5)
        try store.capture([.file("/Users/me/b.pdf"), .file("/Users/me/c.pdf")], source: app, now: 6)
        add(image(9), at: 7)
        let all = store.list(query: "", kind: .all)
        XCTAssertEqual(all.counts, BoardCounts(all: 8, text: 5, files: 2, images: 1))
        let files = store.list(query: "", kind: .files)
        XCTAssertEqual(files.entries.map(\.title).sorted(), ["b.pdf", "c.pdf"])
        XCTAssertEqual(files.counts, all.counts)
        XCTAssertEqual(store.list(query: "", kind: .images).entries.count, 1)
        XCTAssertEqual(store.list(query: "", kind: .text).entries.count, 5)
    }

    func testSearchMatchesTermsCaseInsensitivelyAndCapsAt200() {
        add(.text("Hello World"), at: 1)
        add(.text("goodbye"), at: 2)
        add(image(3), at: 3)
        XCTAssertEqual(titles("world"), ["Hello World"])
        XCTAssertEqual(titles("wor HEL"), ["Hello World"])
        XCTAssertEqual(titles("hello moon"), [])
        XCTAssertEqual(titles("4\u{00D7}3"), ["PNG Image"])
        XCTAssertEqual(store.list(query: "o", kind: .all).counts.text, 2)
        for i in 0..<250 { add(.text("match \(i)"), at: Double(10 + i)) }
        XCTAssertEqual(store.list(query: "match", kind: .all).entries.count, 200)
        XCTAssertEqual(store.list(query: "match", kind: .all).entries.first?.title, "match 249")
    }

    func testEmptyQueryListsPinnedAndThousandNewest() throws {
        add(.text("pinned"), at: 0)
        try store.togglePin(id(of: "pinned"), now: 0)
        for i in 1...1_005 { add(.text("n\(i)"), at: Double(i)) }
        let entries = store.list(query: "", kind: .all).entries
        XCTAssertEqual(entries.count, 1_001)
        XCTAssertEqual(entries.first?.title, "pinned")
        XCTAssertEqual(entries.last?.title, "n6")
    }

    func testSensitiveSourceIsFlaggedAtInsert() {
        add(.text("token"), at: 1, from: SourceApp(bundleID: "com.bitwarden.desktop", name: "Bitwarden"))
        add(.text("note"), at: 2)
        XCTAssertEqual(store.list(query: "", kind: .all).entries.map(\.sensitive), [false, true])
    }

    func testDeleteRemovesTheImageFileWhenUnreferenced() throws {
        add(image(4), at: 1)
        let id = id(of: "PNG Image")
        XCTAssertNotNil(store.imageData(id))
        try store.delete(id)
        XCTAssertEqual(store.count, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: images.path), [])
    }
}
