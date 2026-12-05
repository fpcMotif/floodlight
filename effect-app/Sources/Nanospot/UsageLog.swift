import Foundation

/// Query history per scope and app-open counts, kept in one small JSON file.
/// Caps: 1,000 queries and 500 apps. Main actor only.
@MainActor
final class UsageLog {
    private struct AppOpen: Codable { var opens: Int; var last: Date }
    private struct Stored: Codable {
        var queries: [HistoryScope: [String]] = [:]
        var apps: [String: AppOpen] = [:]
    }

    private let file: URL?
    private var stored = Stored()
    private let now: () -> Date

    init(file: URL?, now: @escaping () -> Date = Date.init) {
        self.file = file
        self.now = now
        if let file, let data = try? Data(contentsOf: file),
           let decoded = try? JSONDecoder().decode(Stored.self, from: data) { stored = decoded }
    }

    func recordQuery(_ query: String, scope: HistoryScope) {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        var list = stored.queries[scope, default: []].filter { $0 != trimmed }
        list.insert(trimmed, at: 0)
        stored.queries[scope] = Array(list.prefix(1_000))
        save()
    }

    /// The newest recorded query that extends `prefix` case-insensitively, or nil.
    func completion(for prefix: String, scope: HistoryScope) -> String? {
        guard !prefix.isEmpty else { return nil }
        let lower = prefix.lowercased()
        return stored.queries[scope]?.first { $0.count > prefix.count && $0.lowercased().hasPrefix(lower) }
    }

    func recordAppOpen(path: String) {
        var entry = stored.apps[path] ?? AppOpen(opens: 0, last: now())
        entry.opens += 1
        entry.last = now()
        stored.apps[path] = entry
        if stored.apps.count > 500, let oldest = stored.apps.min(by: { $0.value.last < $1.value.last })?.key {
            stored.apps.removeValue(forKey: oldest)
        }
        save()
    }

    /// Paths ranked by `opens / (1 + hours since last open)`, ties broken by recency.
    func mostOpened(limit: Int) -> [String] {
        let date = now()
        func rank(_ open: AppOpen) -> Double {
            Double(open.opens) / (1 + max(0, date.timeIntervalSince(open.last)) / 3_600)
        }
        return stored.apps.sorted { lhs, rhs in
            let (left, right) = (rank(lhs.value), rank(rhs.value))
            return left == right ? lhs.value.last > rhs.value.last : left > right
        }.prefix(limit).map(\.key)
    }

    func clearQueries() { stored.queries.removeAll(); save() }
    func clearAppOpens() { stored.apps.removeAll(); save() }

    private func save() {
        guard let file, let data = try? JSONEncoder().encode(stored) else { return }
        try? data.write(to: file, options: .atomic)
    }
}
