import Foundation

package struct SearchSnapshot: Sendable, Equatable {
    package let candidates: [SearchItem]
    package let totalMatches: [SearchItemKind: Int]
    package let pendingKinds: Set<SearchItemKind>
    package let isSettled: Bool
    // periphery:ignore - Snapshot contract carries degradation while visible UI is deferred.
    package let isDegraded: Bool

    package init(
        candidates: [SearchItem],
        totalMatches: [SearchItemKind: Int],
        pendingKinds: Set<SearchItemKind>,
        isDegraded: Bool
    ) {
        self.candidates = candidates
        self.totalMatches = totalMatches
        self.pendingKinds = pendingKinds
        isSettled = pendingKinds.isEmpty
        self.isDegraded = isDegraded
    }
}

package protocol SourceSearching: Sendable {
    func warmUp() async
    func search(_ query: String, immediate: Bool) async -> AsyncStream<SearchSnapshot>
    // periphery:ignore - Explicit Search Execution lifecycle seam.
    func cancel() async
    func changeScope(to url: URL) async throws
    func rebuild() async throws
    func trackSelection(
        of candidateID: SearchItem.ID,
        selectedURL: URL,
        for query: String
    ) async
}

/// The deliberately specialised file-source seam. Unlike catalogs, a file
/// source has scope mutation, content search, and rebuild capabilities.
package protocol FileSource: Sendable {
    func start() async throws
    func indexedItems(for query: String, limit: Int) async throws -> [SearchItem]
    func contentItems(for query: String) async throws -> [SearchItem]
    func changeScope(to url: URL) async throws
    func rebuild() async throws
    func track(query: String, selectedURL: URL)
}

fileprivate enum Provenance: Hashable, Sendable {
    case files
    case applications
    case settings

    var startupLogSource: String {
        switch self {
        case .files: "files startup"
        case .applications: "applications startup"
        case .settings: "settings startup"
        }
    }
}

fileprivate struct OperationTicket {
    let token: UInt64
    let task: Task<Result<Void, any Error>, Never>
}

fileprivate func captureResult(
    _ operation: @escaping @Sendable () async throws -> Void
) async -> Result<Void, any Error> {
    do {
        try await operation()
        return .success(())
    } catch {
        return .failure(error)
    }
}

fileprivate struct StartupRegistry {
    private var ready: Set<Provenance> = []
    private var inFlight: [Provenance: OperationTicket] = [:]
    private var nextToken: UInt64 = 0

    func isReady(_ source: Provenance) -> Bool {
        ready.contains(source)
    }

    func readinessSnapshot() -> Set<Provenance> {
        ready
    }

    mutating func begin(
        _ source: Provenance,
        operation: @escaping @Sendable () async throws -> Void
    ) -> OperationTicket? {
        guard !ready.contains(source) else { return nil }
        if let existing = inFlight[source] { return existing }
        nextToken &+= 1
        let ticket = OperationTicket(
            token: nextToken,
            task: Task { await captureResult(operation) }
        )
        inFlight[source] = ticket
        return ticket
    }

    mutating func finish(
        _ source: Provenance,
        ticket: OperationTicket,
        result: Result<Void, any Error>
    ) -> Bool {
        guard inFlight[source]?.token == ticket.token else { return false }
        inFlight[source] = nil
        if case .success = result { ready.insert(source) }
        return true
    }
}

fileprivate struct MutationQueue {
    private var active: OperationTicket?
    private var nextToken: UInt64 = 0

    var pending: Task<Result<Void, any Error>, Never>? {
        active?.task
    }

    mutating func enqueue(
        _ operation: @escaping @Sendable () async throws -> Void
    ) -> OperationTicket {
        let predecessor = active?.task
        nextToken &+= 1
        let ticket = OperationTicket(
            token: nextToken,
            task: Task {
                if let predecessor { _ = await predecessor.value }
                return await captureResult(operation)
            }
        )
        active = ticket
        return ticket
    }

    mutating func finish(_ ticket: OperationTicket) -> Bool {
        guard active?.token == ticket.token else { return false }
        active = nil
        return true
    }
}

package actor SourceSearchEngine: SourceSearching {
    private struct Execution {
        let token: UInt64
        let query: String
        let immediate: Bool
        let continuation: AsyncStream<SearchSnapshot>.Continuation
        var task: Task<Void, Never>?
    }

    private let files: any FileSource
    private let applications: any Catalog
    private let settings: any Catalog
    private var startups = StartupRegistry()
    private var mutations = MutationQueue()
    private var execution: Execution?
    private var selectionProvenance: [String: [SearchItem.ID: Provenance]] = [:]
    private var provenanceQueries: [String] = []
    private var pendingSearchToken: UInt64?
    private var nextToken: UInt64 = 0

    package init(
        files: any FileSource,
        applications: any Catalog,
        settings: any Catalog
    ) {
        self.files = files
        self.applications = applications
        self.settings = settings
    }

    package func warmUp() async {
        let readinessBefore = startups.readinessSnapshot()
        _ = await ensureStarted()
        async let applicationRefresh = isolated(false, source: "applications refresh") {
            try await self.applications.refreshIfNeeded()
        }
        async let settingsRefresh = isolated(false, source: "settings refresh") {
            try await self.settings.refreshIfNeeded()
        }
        let refreshes = await (applicationRefresh, settingsRefresh)
        let readinessChanged = readinessBefore != startups.readinessSnapshot()
        let refreshesMovedOrFailed = refreshes.0.value || refreshes.1.value
            || refreshes.0.failed || refreshes.1.failed
        guard readinessChanged || refreshesMovedOrFailed,
              let active = invalidateActiveExecution()
        else { return }
        restart(active)
    }

    package func search(
        _ query: String,
        immediate: Bool = false
    ) async -> AsyncStream<SearchSnapshot> {
        guard !Task.isCancelled else { return finishedStream() }
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        nextToken &+= 1
        let token = nextToken
        pendingSearchToken = token
        if let mutation = mutations.pending {
            _ = await mutation.value
        }
        guard !Task.isCancelled else {
            if pendingSearchToken == token {
                pendingSearchToken = nil
                resumeInvalidatedExecutionIfNeeded()
            }
            return finishedStream()
        }
        guard pendingSearchToken == token else { return finishedStream() }
        pendingSearchToken = nil
        finishActiveExecution()
        guard !normalized.isEmpty else { return finishedStream() }

        var continuation: AsyncStream<SearchSnapshot>.Continuation!
        let stream = AsyncStream<SearchSnapshot>(bufferingPolicy: .bufferingNewest(1)) {
            continuation = $0
        }
        execution = Execution(
            token: token,
            query: normalized,
            immediate: immediate,
            continuation: continuation
        )
        continuation.onTermination = { [weak self] _ in
            Task { await self?.cancel(token: token) }
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await execute(token: token, query: normalized, immediate: immediate)
        }
        execution?.task = task
        return stream
    }

    // periphery:ignore - Explicit Search Execution lifecycle seam.
    package func cancel() async {
        guard !Task.isCancelled else { return }
        pendingSearchToken = nil
        finishActiveExecution()
    }

    package func changeScope(to url: URL) async throws {
        try await performFileMutation { [files] in try await files.changeScope(to: url) }
    }

    package func rebuild() async throws {
        try await performFileMutation { [files] in try await files.rebuild() }
    }

    private func performFileMutation(
        _ operation: @escaping @Sendable () async throws -> Void
    ) async throws {
        let active = invalidateActiveExecution()
        let ticket = mutations.enqueue { [weak self] in
            guard let self else { throw CancellationError() }
            try await ensureFilesReady()
            try await operation()
        }
        let result = await ticket.task.value
        if mutations.finish(ticket), let active {
            restart(active)
        }
        try result.get()
    }

    package func trackSelection(
        of candidateID: SearchItem.ID,
        selectedURL: URL,
        for query: String
    ) async {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let source = selectionProvenance[normalized]?[candidateID] else { return }
        switch source {
        case .files: files.track(query: query, selectedURL: selectedURL)
        case .applications: applications.track(query: query, selectedURL: selectedURL)
        case .settings: settings.track(query: query, selectedURL: selectedURL)
        }
    }

    private func execute(token: UInt64, query: String, immediate: Bool) async {
        let searchSignpost = FloodlightPerformance.begin("SourceSearch")
        defer { FloodlightPerformance.end("SourceSearch", id: searchSignpost) }

        if let mutation = mutations.pending { _ = await mutation.value }
        guard isCurrent(token), !Task.isCancelled else { return }
        let appPage = applications.immediatePage(for: query, limit: 12)
        let settingsPage = settings.immediatePage(for: query, limit: 24)
        let immediateCandidates = merge([
            (appPage.items, Provenance.applications),
            (settingsPage.items, Provenance.settings),
        ])
        var initialPending: Set<SearchItemKind> = [.application, .file, .folder]
        if !startups.isReady(.settings) { initialPending.insert(.systemSetting) }
        publish(
            token: token,
            snapshot: SearchSnapshot(
                candidates: immediateCandidates.items,
                totalMatches: totals(for: immediateCandidates.items, overrides: [
                    .application: appPage.totalMatched,
                    .systemSetting: settingsPage.totalMatched,
                ]),
                pendingKinds: initialPending,
                isDegraded: false
            ),
            provenance: immediateCandidates.provenance
        )

        if !immediate {
            try? await Task.sleep(for: .milliseconds(appPage.items.isEmpty ? 15 : 20))
        }
        guard isCurrent(token), !Task.isCancelled else { return }
        var degraded = await ensureStarted()
        guard isCurrent(token), !Task.isCancelled else { return }

        async let applicationRefresh = isolated(false, source: "applications refresh") {
            try await self.applications.refreshIfNeeded()
        }
        async let settingsRefresh = isolated(false, source: "settings refresh") {
            try await self.settings.refreshIfNeeded()
        }
        let refreshes = await (applicationRefresh, settingsRefresh)
        degraded = degraded || refreshes.0.failed || refreshes.1.failed
        guard isCurrent(token), !Task.isCancelled else { return }

        // Both real catalogs can acquire their first snapshot in start(), and
        // refresh may replace it again. Never carry the pre-start pages into
        // an indexed or settled snapshot.
        let currentAppPage = applications.immediatePage(for: query, limit: 12)
        let currentSettingsPage = settings.immediatePage(for: query, limit: 24)

        let indexedSignpost = FloodlightPerformance.begin("IndexedSourceSearch")
        async let file = isolated([]) { try await self.files.indexedItems(for: query, limit: 12) }
        async let app = isolated([]) { try await self.applications.indexedItems(
            for: query,
            limit: 12
        ) }
        let (indexedFiles, indexedApps) = await (file, app)
        FloodlightPerformance.end("IndexedSourceSearch", id: indexedSignpost)
        degraded = degraded || indexedFiles.failed || indexedApps.failed
        guard isCurrent(token), !Task.isCancelled else { return }

        let indexedCandidates = merge([
            (currentAppPage.items, .applications),
            (indexedApps.value, .applications),
            (currentSettingsPage.items, .settings),
            (indexedFiles.value, .files),
        ])
        let contentEligible = query.utf8.count >= 3 && indexedFiles.value.count < 12
        publish(
            token: token,
            snapshot: SearchSnapshot(
                candidates: indexedCandidates.items,
                totalMatches: totals(for: indexedCandidates.items, overrides: [
                    .application: max(currentAppPage.totalMatched, indexedApps.value.count),
                    .systemSetting: currentSettingsPage.totalMatched,
                ]),
                pendingKinds: contentEligible ? [.file] : [],
                isDegraded: degraded
            ),
            provenance: indexedCandidates.provenance
        )
        guard contentEligible else { return }
        try? await Task.sleep(for: .milliseconds(30))
        guard isCurrent(token), !Task.isCancelled else { return }
        let contentSignpost = FloodlightPerformance.begin("ContentSourceSearch")
        let content = await isolated([]) { try await self.files.contentItems(for: query) }
        FloodlightPerformance.end("ContentSourceSearch", id: contentSignpost)
        degraded = degraded || content.failed
        guard isCurrent(token), !Task.isCancelled else { return }
        let complete = merge([
            (currentAppPage.items, .applications),
            (indexedApps.value, .applications),
            (currentSettingsPage.items, .settings),
            (indexedFiles.value, .files),
            (content.value, .files),
        ])
        publish(
            token: token,
            snapshot: SearchSnapshot(
                candidates: complete.items,
                totalMatches: totals(for: complete.items, overrides: [
                    .application: max(currentAppPage.totalMatched, indexedApps.value.count),
                    .systemSetting: currentSettingsPage.totalMatched,
                ]),
                pendingKinds: [],
                isDegraded: degraded
            ),
            provenance: complete.provenance
        )
    }

    private func isolated<Value: Sendable>(
        _ fallback: Value,
        source: String = "search source",
        _ operation: @escaping @Sendable () async throws -> Value
    ) async -> (value: Value, failed: Bool) {
        do {
            return try await (operation(), false)
        } catch is CancellationError {
            return (fallback, false)
        } catch {
            log(error, source: source)
            return (fallback, true)
        }
    }

    private func ensureStarted() async -> Bool {
        async let fileResult = start(.files)
        async let applicationResult = start(.applications)
        async let settingsResult = start(.settings)
        let results = await (fileResult, applicationResult, settingsResult)
        if case (.success, .success, .success) = results { return false }
        return true
    }

    private func ensureFilesReady() async throws {
        try await start(.files).get()
    }

    private func start(_ source: Provenance) async -> Result<Void, any Error> {
        let operation: @Sendable () async throws -> Void = switch source {
        case .files: { [files] in try await files.start() }
        case .applications: { [applications] in try await applications.start() }
        case .settings: { [settings] in try await settings.start() }
        }
        guard let ticket = startups.begin(source, operation: operation) else {
            return .success(())
        }
        let result = await ticket.task.value
        if startups.finish(source, ticket: ticket, result: result),
           case let .failure(error) = result
        {
            log(error, source: source.startupLogSource)
        }
        return result
    }

    private nonisolated func log(_ error: any Error, source: String) {
        NSLog("Floodlight %@ failed: %@", source, String(describing: error))
    }

    private func merge(_ sources: [([SearchItem], Provenance)])
        -> (items: [SearchItem], provenance: [SearchItem.ID: Provenance])
    {
        var seen = Set<SearchItem.ID>(), items: [SearchItem] = [],
            provenance: [SearchItem.ID: Provenance] = [:]
        for (candidates, source) in sources {
            for candidate in candidates where seen.insert(candidate.id).inserted {
                items.append(candidate)
                provenance[candidate.id] = source
            }
        }
        // The shell owns the final command/calculator/web merge and ranks the
        // complete list once. Sorting this partial list would repeat that work
        // for every progressive snapshot.
        return (items, provenance)
    }

    private func totals(
        for candidates: [SearchItem],
        overrides: [SearchItemKind: Int]
    ) -> [SearchItemKind: Int] {
        var result: [SearchItemKind: Int] = [:]
        for candidate in candidates {
            result[candidate.kind, default: 0] += 1
        }
        for (kind, count) in overrides {
            result[kind] = max(result[kind, default: 0], count)
        }
        return result
    }

    private func publish(
        token: UInt64,
        snapshot: SearchSnapshot,
        provenance: [SearchItem.ID: Provenance]
    ) {
        guard let execution, execution.token == token else { return }
        selectionProvenance[execution.query] = provenance
        provenanceQueries.removeAll { $0 == execution.query }
        provenanceQueries.append(execution.query)
        while provenanceQueries.count > 2 {
            selectionProvenance.removeValue(forKey: provenanceQueries.removeFirst())
        }
        execution.continuation.yield(snapshot)
    }

    private func isCurrent(_ token: UInt64) -> Bool {
        execution?.token == token
            && (pendingSearchToken == nil || pendingSearchToken == token)
    }

    private func finishedStream() -> AsyncStream<SearchSnapshot> {
        AsyncStream { $0.finish() }
    }

    private func cancel(token: UInt64) {
        if execution?.token == token { finishActiveExecution() }
    }

    private func invalidateActiveExecution() -> (token: UInt64, query: String, immediate: Bool)? {
        guard let execution else { return nil }
        execution.task?.cancel()
        self.execution?.task = nil
        self.execution?.continuation.yield(SearchSnapshot(
            candidates: [],
            totalMatches: [:],
            pendingKinds: [.application, .file, .folder, .systemSetting],
            isDegraded: false
        ))
        return (execution.token, execution.query, execution.immediate)
    }

    private func restart(_ active: (token: UInt64, query: String, immediate: Bool)) {
        guard execution?.token == active.token,
              execution?.task == nil,
              pendingSearchToken == nil
        else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await execute(token: active.token, query: active.query, immediate: active.immediate)
        }
        execution?.task = task
    }

    private func resumeInvalidatedExecutionIfNeeded() {
        guard pendingSearchToken == nil, let execution, execution.task == nil else { return }
        restart((execution.token, execution.query, execution.immediate))
    }

    private func finishActiveExecution() {
        execution?.task?.cancel()
        execution?.continuation.finish()
        execution = nil
    }
}
