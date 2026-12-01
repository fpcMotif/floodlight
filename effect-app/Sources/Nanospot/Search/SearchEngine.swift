import AppKit
import UniformTypeIdentifiers

@MainActor
final class SearchEngine {
    static let maxRows = 80
    static let maxFileHits = 160
    static let maxSuggestions = 4
    static let maxSuggestedApps = 6
    /// Apps outrank files that score the same.
    static let appBonus = 60
    /// Lifts an app the query begins to level with a file named exactly the query.
    static let appPrefixBonus = NameMatch.bonusExactName - NameMatch.bonusNamePrefix
    static let ownWriteType = NSPasteboard.PasteboardType("com.nanospot.own-write")

    private struct Candidate {
        let kind: RowKind
        let title: String
        let subtitle: String
        let path: String
        let score: Int
    }

    let apps: [InstalledApp]
    private let usage: UsageLog
    private let hide: @MainActor () -> Void
    private let root: String
    private let indexURL: URL
    private var files: FileIndex?
    private var rebuilding = false
    private var rebuildQueued = false
    private var buildError: String?
    private var reportedState: IndexState
    private var indexObservers: [Int: @MainActor (IndexState) -> Void] = [:]
    private var nextObserver = 0
    private let byteFormatter = ByteCountFormatter()
    private let dateFormatter = RelativeDateTimeFormatter()

    init(usage: UsageLog, supportDirectory: URL, hide: @escaping @MainActor () -> Void,
         appFolders: [URL] = AppCatalog.defaultFolders, root: String = NSHomeDirectory()) {
        self.usage = usage
        self.hide = hide
        self.root = root
        indexURL = supportDirectory.appendingPathComponent("names.flix")
        apps = AppCatalog.scan(appFolders)
        files = try? FileIndex(path: indexURL.path, root: root)
        reportedState = files == nil ? .missing : .ready
        byteFormatter.countStyle = .file
    }

    var indexState: IndexState {
        rebuilding ? .indexing : files == nil ? .missing : .ready
    }

    /// Calls `observer` after every index state change until the returned cancel runs.
    func observeIndex(_ observer: @escaping @MainActor (IndexState) -> Void) -> @MainActor () -> Void {
        nextObserver += 1
        let id = nextObserver
        indexObservers[id] = observer
        return { [weak self] in self?.indexObservers[id] = nil }
    }

    /// Builds the index off the main thread and swaps it in. A request during a build runs one more build after it.
    func rebuildIndex() {
        guard !rebuilding else { rebuildQueued = true; return }
        rebuilding = true
        reportIndexState()
        let root = root, target = indexURL
        DispatchQueue.global(qos: .utility).async {
            let outcome = Result { try Self.build(root: root, into: target) }
            Task { @MainActor in self.finishRebuild(outcome) }
        }
    }

    nonisolated private static func build(root: String, into target: URL) throws {
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = target.path + ".building"
        try FileIndex.build(root: root, into: staging)
        guard rename(staging, target.path) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path])
        }
    }

    private func finishRebuild(_ outcome: Result<Void, Error>) {
        rebuilding = false
        switch outcome {
        case .success:
            buildError = nil
            files = try? FileIndex(path: indexURL.path, root: root)
        case .failure(let error):
            buildError = error.localizedDescription
        }
        reportIndexState()
        if rebuildQueued {
            rebuildQueued = false
            rebuildIndex()
        }
    }

    private func reportIndexState() {
        let state = indexState
        guard state != reportedState else { return }
        reportedState = state
        for observer in indexObservers.values { observer(state) }
    }

    func search(_ request: SearchRequest) -> SearchReply {
        let query = request.query.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
        let rows = query.isEmpty ? [] : composedRows(query: query, suggestions: request.suggestions)
        var counts = FilterCounts()
        for row in rows { for filter in row.filters { counts[filter] += 1 } }
        let filter = counts[request.filter] == 0 ? .all : request.filter
        return SearchReply(rows: filter == .all ? rows : rows.filter { $0.filters.contains(filter) },
                           counts: counts, index: indexState, error: buildError)
    }

    func suggested() -> [ResultRow] {
        let catalog = Dictionary(apps.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        return usage.mostOpened(limit: 500).compactMap { catalog[$0] }.prefix(Self.maxSuggestedApps).map {
            appRow(Candidate(kind: .app, title: $0.title, subtitle: parent(of: $0.path), path: $0.path, score: 0))
        }
    }

    func act(_ request: RowActionRequest) {
        hide()
        usage.recordQuery(request.query, scope: .search)
        let row = request.row
        let target = row.kind == .web ? row.url.flatMap(URL.init(string:)) : row.path.map { URL(fileURLWithPath: $0) }
        guard let target else { return }
        switch request.action {
        case .open:
            if row.kind != .web, let path = row.path, path.hasSuffix(".app") { usage.recordAppOpen(path: path) }
            NSWorkspace.shared.open(target)
        case .reveal:
            guard target.isFileURL, FileManager.default.fileExists(atPath: target.path) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([target])
        case .copy:
            let board = NSPasteboard.general
            board.clearContents()
            board.writeObjects([target as NSURL])
            if row.kind == .web, let url = row.url { board.setString(url, forType: .string) }
            board.setData(Data(), forType: Self.ownWriteType)
        }
    }

    /// Ranked apps and files, the Link Row when the query reads as a link, then the Google row.
    func baseRows(query: String) -> [ResultRow] {
        var candidates = scoredApps(query: query) + fileCandidates(query: query)
        candidates = candidates.enumerated().sorted { lhs, rhs in
            if lhs.element.score != rhs.element.score { return lhs.element.score > rhs.element.score }
            let (left, right) = (lhs.element.title.utf8.count, rhs.element.title.utf8.count)
            return left != right ? left < right : lhs.offset < rhs.offset
        }.map(\.element)
        let link = WebQuery.link(in: query)
        var rows = candidates.prefix(Self.maxRows - (link == nil ? 1 : 2)).map(row)
        if let link {
            let linkRow = webRow(.link, title: "Open \(WebQuery.host(of: link) ?? query)", subtitle: link, url: link)
            let exact = rows.firstIndex { ($0.kind == .app || $0.kind == .file) && $0.title.caseInsensitiveCompare(query) == .orderedSame }
            if let exact {
                let match = rows.remove(at: exact)
                rows.insert(contentsOf: [match, linkRow], at: 0)
            } else {
                rows.insert(linkRow, at: 0)
            }
        }
        rows.append(webRow(.google, title: "Google", subtitle: "google.com", url: WebQuery.url(prefix: WebQuery.googlePrefix, query: query)))
        return rows
    }

    private func composedRows(query: String, suggestions: [String]) -> [ResultRow] {
        var rows = baseRows(query: query)
        var ids = Set(rows.map(\.id))
        for suggestion in suggestions.filter({ !$0.isEmpty }).prefix(Self.maxSuggestions) {
            let url = WebQuery.url(prefix: WebQuery.googlePrefix, query: suggestion)
            guard ids.insert(url).inserted else { continue }
            rows.append(webRow(.suggestion, title: suggestion, subtitle: "google.com", url: url,
                               boldFrom: Self.sharedPrefixLength(suggestion, query)))
        }
        guard !WebQuery.isPathLike(query), !rows.contains(where: { $0.web == .link }) else { return rows }
        for engine in WebQuery.engines {
            rows.append(webRow(.engine, title: engine.title, subtitle: engine.host,
                               url: WebQuery.url(prefix: engine.urlPrefix, query: query)))
        }
        return rows
    }

    /// UTF-16 length of the case-insensitive prefix `title` shares with `query`.
    static func sharedPrefixLength(_ title: String, _ query: String) -> Int {
        var end = title.startIndex
        for (character, typed) in zip(title, query) {
            guard character.lowercased() == typed.lowercased() else { break }
            end = title.index(after: end)
        }
        return title[..<end].utf16.count
    }

    private func scoredApps(query: String) -> [Candidate] {
        let terms = NameMatch.terms(query)
        let lowered = query.lowercased()
        return apps.compactMap { app in
            var best: Int?
            var prefix = false
            for name in app.names {
                guard let score = NameMatch.score(name, terms: terms) else { continue }
                best = max(best ?? score, score)
                prefix = prefix || name.lowercased().hasPrefix(lowered)
            }
            guard let best else { return nil }
            let score = best + (prefix ? Self.appPrefixBonus : 0) + Self.appBonus
            return Candidate(kind: .app, title: app.title, subtitle: parent(of: app.path), path: app.path, score: score)
        }
    }

    private func fileCandidates(query: String) -> [Candidate] {
        guard let files else { return [] }
        let prefix = files.root.hasSuffix("/") ? files.root : files.root + "/"
        let candidates = files.search(query, limit: Self.maxFileHits).lazy.compactMap { hit -> Candidate? in
            guard !hit.path.hasSuffix(".app"), !hit.path.contains(".app/") else { return nil }
            let relative = hit.path.hasPrefix(prefix) ? String(hit.path.dropFirst(prefix.count)) : hit.path
            return Candidate(kind: hit.isDirectory ? .folder : .file, title: (hit.path as NSString).lastPathComponent,
                             subtitle: relative, path: hit.path, score: Int(hit.score))
        }
        return Array(candidates.prefix(Self.maxRows))
    }

    private func row(_ candidate: Candidate) -> ResultRow {
        switch candidate.kind {
        case .app: appRow(candidate)
        case .folder: pathRow(candidate, detail: "Folder", filters: [.all, .folders])
        default: pathRow(candidate, detail: fileDetail(candidate.path), filters: Self.fileFilters(candidate.title))
        }
    }

    private func appRow(_ candidate: Candidate) -> ResultRow {
        pathRow(candidate, detail: "Application", filters: [.all, .apps])
    }

    private func pathRow(_ candidate: Candidate, detail: String, filters: [SearchFilter]) -> ResultRow {
        ResultRow(id: candidate.path, kind: candidate.kind, title: candidate.title, subtitle: candidate.subtitle,
                  detail: detail, path: candidate.path, url: nil, web: nil, symbol: nil, boldFrom: nil, filters: filters)
    }

    private func webRow(_ flavor: WebFlavor, title: String, subtitle: String, url: String, boldFrom: Int? = nil) -> ResultRow {
        ResultRow(id: url, kind: .web, title: title, subtitle: subtitle, detail: "", path: nil, url: url, web: flavor,
                  symbol: flavor == .link ? "globe.americas.fill" : "magnifyingglass", boldFrom: boldFrom, filters: [.all])
    }

    private func parent(of path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    private func fileDetail(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .localizedTypeDescriptionKey])
        let kind = values?.localizedTypeDescription ?? UTType(filenameExtension: url.pathExtension)?.localizedDescription
        return [
            values?.fileSize.map { byteFormatter.string(fromByteCount: Int64($0)) },
            values?.contentModificationDate.map { dateFormatter.localizedString(for: $0, relativeTo: Date()) },
            kind,
        ].compactMap { $0 }.joined(separator: " · ")
    }

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp", "avif", "svg"]
    static let documentExtensions: Set<String> = [
        "azw", "azw3", "cbr", "cbz", "csv", "djvu", "doc", "docx", "epub", "fb2", "key", "md", "mobi",
        "numbers", "pages", "ppt", "pptx", "rtf", "txt", "xls", "xlsx",
    ]

    static func fileFilters(_ name: String) -> [SearchFilter] {
        let ext = (name as NSString).pathExtension.lowercased()
        var filters: [SearchFilter] = [.all, .files]
        if ext == "pdf" { filters.append(.pdfs) }
        if imageExtensions.contains(ext) { filters.append(.images) }
        if documentExtensions.contains(ext) { filters.append(.documents) }
        return filters
    }
}

extension FilterCounts {
    subscript(filter: SearchFilter) -> Int {
        get {
            switch filter {
            case .all: all
            case .apps: apps
            case .files: files
            case .folders: folders
            case .pdfs: pdfs
            case .images: images
            case .documents: documents
            }
        }
        set {
            switch filter {
            case .all: all = newValue
            case .apps: apps = newValue
            case .files: files = newValue
            case .folders: folders = newValue
            case .pdfs: pdfs = newValue
            case .images: images = newValue
            case .documents: documents = newValue
            }
        }
    }
}
