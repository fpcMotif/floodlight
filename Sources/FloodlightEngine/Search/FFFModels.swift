import Foundation

enum FFFIndexError: LocalizedError, Sendable {
    case invalidResult
    case message(String)

    var errorDescription: String? {
        switch self {
        case .invalidResult:
            "FFF returned an invalid result."
        case let .message(message):
            message
        }
    }
}

/// A file or directory returned by an FFF filename search.
struct FFFSearchResult: Equatable, Sendable {
    let name: String
    let relativePath: String
    let url: URL
    let isDirectory: Bool
    let score: Int
    let modified: UInt64
    let size: UInt64
}

/// A line of file content returned by an FFF content search.
struct FFFContentMatch: Equatable, Sendable {
    let name: String
    let relativePath: String
    let url: URL
    let line: UInt64
    let snippet: String
}

/// The current state of the asynchronous FFF scan and filesystem watcher.
struct FFFIndexProgress: Equatable, Sendable {
    // periphery:ignore - production polls only isScanning; the scan benchmark
    // reports this count, and the index does not see test targets.
    let scannedFiles: UInt64
    let isScanning: Bool
    // periphery:ignore - the live-watcher tests must not touch the tree before
    // FSEvents is armed, and the index does not see test targets.
    let isWatcherReady: Bool
}

typealias IndexedSearchItem = FFFSearchResult
