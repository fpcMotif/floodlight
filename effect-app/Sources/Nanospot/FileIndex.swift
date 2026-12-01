import Foundation
import NanospotCore

struct FileHit: Equatable, Sendable {
    let path: String
    let isDirectory: Bool
    let score: Int32
}

struct FileIndexError: LocalizedError {
    let code: Int32
    var errorDescription: String? { "nanospot-core error \(code)" }
}

/// One mapped index from core/. The handle is immutable after open, so searches may run on any thread.
final class FileIndex: @unchecked Sendable {
    let root: String
    private let handle: OpaquePointer

    init(path: String, root: String) throws {
        var out: OpaquePointer?
        let code = ns_index_open(path, &out)
        guard code == 0, let out else { throw FileIndexError(code: code) }
        handle = out
        self.root = root
    }

    deinit { ns_index_close(handle) }

    var count: Int { Int(ns_index_count(handle)) }

    @discardableResult
    static func build(root: String, into path: String) throws -> Int {
        let count = ns_index_build(root, path)
        guard count >= 0 else { throw FileIndexError(code: count) }
        return Int(count)
    }

    func search(_ query: String, limit: Int) -> [FileHit] {
        let capacity = min(max(limit, 0), 256)
        guard capacity > 0, !query.isEmpty else { return [] }
        var hits = [ns_hit](repeating: ns_hit(), count: capacity)
        let found = Int(ns_search(handle, query, &hits, UInt32(capacity)))
        var buffer = [CChar](repeating: 0, count: 4096)
        return hits.prefix(found).compactMap { hit in
            let length = ns_relative_path(handle, hit.id, &buffer, UInt32(buffer.count))
            guard length > 0 else { return nil }
            let relative = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            return FileHit(path: (root as NSString).appendingPathComponent(relative),
                           isDirectory: ns_is_dir(handle, hit.id), score: hit.score)
        }
    }
}
