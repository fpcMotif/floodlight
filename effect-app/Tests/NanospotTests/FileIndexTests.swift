import XCTest
@testable import NanospotHost

final class FileIndexTests: XCTestCase {
    func testBuildOpenAndSearchThroughCore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Music/Albums"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: root.appendingPathComponent("Music/Albums/kind-of-blue.flac").path, contents: Data())
        let indexPath = root.appendingPathComponent("files.flix").path

        XCTAssertEqual(try FileIndex.build(root: root.path, into: indexPath), 3)
        let index = try FileIndex(path: indexPath, root: root.path)
        let hits = index.search("blue", limit: 8)

        XCTAssertEqual(hits.first?.path, root.appendingPathComponent("Music/Albums/kind-of-blue.flac").path)
        XCTAssertEqual(hits.first?.isDirectory, false)
        XCTAssertTrue(index.search("", limit: 8).isEmpty)
        XCTAssertThrowsError(try FileIndex(path: root.appendingPathComponent("missing").path, root: root.path))
    }
}
