import EffectSwiftUI
import Foundation

enum ServiceJSON {
    static func decode<Value: Decodable>(_ type: Value.Type, from value: Any) throws -> Value {
        let data = try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
        return try JSONDecoder().decode(type, from: data)
    }

    static func encode<Value: Encodable>(_ value: Value) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: .fragmentsAllowed)
    }
}

@MainActor
func searchService(engine: SearchEngine, usage: UsageLog) -> NativeAppService {
    NativeAppService("search") {
        NativeAppService.Endpoint(call: { method, input in
            switch method {
            case "search":
                return try ServiceJSON.encode(engine.search(ServiceJSON.decode(SearchRequest.self, from: input)))
            case "suggested":
                return try ServiceJSON.encode(engine.suggested())
            case "act":
                engine.act(try ServiceJSON.decode(RowActionRequest.self, from: input))
                return NSNull()
            case "completion":
                let request = try ServiceJSON.decode(CompletionRequest.self, from: input)
                return usage.completion(for: request.prefix, scope: request.scope) ?? NSNull()
            case "clearHistory":
                usage.clearQueries()
                return NSNull()
            case "clearAppOpens":
                usage.clearAppOpens()
                return NSNull()
            default:
                throw NativeServiceError("Unknown search method: \(method)")
            }
        }, listen: { method, _, emit in
            guard method == "index" else { throw NativeServiceError("Unknown search stream: \(method)") }
            emit(.value(engine.indexState.rawValue))
            return engine.observeIndex { emit(.value($0.rawValue)) }
        })
    }
}

/// Google suggestions keyed by query, kept 5 minutes, at most 32 queries.
@MainActor
final class SuggestionCache {
    static let ttl: TimeInterval = 5 * 60
    static let capacity = 32
    private var entries: [String: (items: [String], fetched: Date)] = [:]
    private let now: () -> Date

    init(now: @escaping () -> Date = Date.init) { self.now = now }

    func items(for query: String) -> [String]? {
        let date = now()
        entries = entries.filter { date.timeIntervalSince($0.value.fetched) < Self.ttl }
        return entries[query]?.items
    }

    func store(_ items: [String], for query: String) {
        let date = now()
        entries = entries.filter { date.timeIntervalSince($0.value.fetched) < Self.ttl }
        entries[query] = nil
        while entries.count >= Self.capacity, let oldest = entries.min(by: { $0.value.fetched < $1.value.fetched })?.key {
            entries[oldest] = nil
        }
        entries[query] = (items, date)
    }
}

enum WebSuggest {
    static let maxItems = 4

    static func accepts(_ query: String) -> Bool {
        (2...256).contains(query.utf8.count)
    }

    /// The strings of a `["query", ["s1", "s2", ...]]` reply, at most 4 non-empty ones. Anything else yields none.
    static func parse(_ data: Data) -> [String] {
        guard let reply = try? JSONSerialization.jsonObject(with: data) as? [Any], reply.count >= 2,
              let list = reply[1] as? [Any] else { return [] }
        return Array(list.compactMap { $0 as? String }.filter { !$0.isEmpty }.prefix(maxItems))
    }
}

@MainActor
func webService() -> NativeAppService {
    webService(cache: SuggestionCache(), session: .shared, enabled: { Settings.webSuggestionsEnabled })
}

@MainActor
func webService(cache: SuggestionCache, session: URLSession, enabled: @escaping @MainActor () -> Bool = { true }) -> NativeAppService {
    NativeAppService("web") {
        NativeAppService.Endpoint(listen: { method, input, emit in
            guard method == "suggest" else { throw NativeServiceError("Unknown web stream: \(method)") }
            let query = (input as? [String: Any])?["query"] as? String ?? ""
            if !enabled() || !WebSuggest.accepts(query) {
                emit(.value([String]()))
                emit(.end)
                return {}
            }
            if let items = cache.items(for: query) {
                emit(.value(items))
                emit(.end)
                return {}
            }
            guard let url = URL(string: WebQuery.url(prefix: WebQuery.suggestPrefix, query: query)) else {
                emit(.value([String]()))
                emit(.end)
                return {}
            }
            var cancelled = false
            let task = session.dataTask(with: url) { data, response, error in
                let ok = error == nil && ((response as? HTTPURLResponse)?.statusCode ?? 0) == 200
                let items = ok ? data.map(WebSuggest.parse) ?? [] : []
                Task { @MainActor in
                    guard !cancelled else { return }
                    if ok { cache.store(items, for: query) }
                    emit(.value(items))
                    emit(.end)
                }
            }
            task.resume()
            return {
                cancelled = true
                task.cancel()
            }
        })
    }
}
