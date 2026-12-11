import FloodlightEngine
import FloodlightTestSupport
import Foundation
import Testing
@testable import Floodlight

@MainActor
struct SearchCoordinatorCommittedScopeTests {
    @Test func pendingScopeChangeHoldsCommittedRootUntilSourceConfirms() async throws {
        let isolated = try IsolatedDefaults(label: "FloodlightCommittedScope")
        let initialRoot = URL(fileURLWithPath: "/tmp/floodlight-scope-initial", isDirectory: true)
        let pendingRoot = URL(fileURLWithPath: "/tmp/floodlight-scope-pending", isDirectory: true)
        let source = GatedScopeSourceSearch()
        let coordinator = try makeCoordinator(
            source: source,
            rootURL: initialRoot,
            defaults: isolated.defaults
        )

        let applyTask = Task { await coordinator.applyRoot(pendingRoot) }
        try await source.waitForPendingCount(1)

        #expect(coordinator.rootURL == initialRoot.standardizedFileURL)
        #expect(isolated.defaults.string(forKey: "index-root") == nil)

        await source.complete(at: 0, with: .success(()))
        let committed = await applyTask.value

        #expect(committed)
        #expect(coordinator.rootURL == pendingRoot.standardizedFileURL)
        #expect(
            isolated.defaults.string(forKey: "index-root") == pendingRoot.standardizedFileURL.path
        )
    }

    @Test func committedScopePersistsCanonicalPathToInjectedDefaults() async throws {
        let isolated = try IsolatedDefaults(label: "FloodlightCommittedScope")
        let initialRoot = URL(fileURLWithPath: "/tmp/floodlight-scope-start", isDirectory: true)
        let chosenRoot = URL(
            fileURLWithPath: "/tmp/floodlight-scope-next/../floodlight-scope-committed",
            isDirectory: true
        )
        let source = GatedScopeSourceSearch(immediateOutcome: .success(()))
        let coordinator = try makeCoordinator(
            source: source,
            rootURL: initialRoot,
            defaults: isolated.defaults
        )

        let committed = await coordinator.applyRoot(chosenRoot)

        #expect(committed)
        #expect(coordinator.rootURL == chosenRoot.standardizedFileURL)
        #expect(
            isolated.defaults.string(forKey: "index-root") == chosenRoot.standardizedFileURL.path
        )
    }

    @Test func failedScopeChangePreservesCommittedRootAndDefaults() async throws {
        let isolated = try IsolatedDefaults(label: "FloodlightCommittedScope")
        let committedRoot = URL(fileURLWithPath: "/tmp/floodlight-scope-good", isDirectory: true)
        let failingRoot = URL(fileURLWithPath: "/tmp/floodlight-scope-bad", isDirectory: true)
        isolated.defaults.set(committedRoot.standardizedFileURL.path, forKey: "index-root")
        let source = GatedScopeSourceSearch(immediateOutcome: .failure(ScopeChangeFailure.denied))
        let coordinator = try makeCoordinator(
            source: source,
            rootURL: committedRoot,
            defaults: isolated.defaults
        )

        let committed = await coordinator.applyRoot(failingRoot)

        #expect(!committed)
        #expect(coordinator.rootURL == committedRoot.standardizedFileURL)
        #expect(
            isolated.defaults.string(forKey: "index-root") == committedRoot.standardizedFileURL.path
        )
    }

    @Test func overlappingScopeChangesCommitOnlyTheLatestGeneration() async throws {
        let isolated = try IsolatedDefaults(label: "FloodlightCommittedScope")
        let initialRoot = URL(fileURLWithPath: "/tmp/floodlight-scope-v0", isDirectory: true)
        let staleRoot = URL(fileURLWithPath: "/tmp/floodlight-scope-v1", isDirectory: true)
        let latestRoot = URL(fileURLWithPath: "/tmp/floodlight-scope-v2", isDirectory: true)
        let source = GatedScopeSourceSearch()
        let coordinator = try makeCoordinator(
            source: source,
            rootURL: initialRoot,
            defaults: isolated.defaults
        )

        let firstTask = Task { await coordinator.applyRoot(staleRoot) }
        try await source.waitForPendingCount(1)
        let secondTask = Task { await coordinator.applyRoot(latestRoot) }
        try await source.waitForPendingCount(2)

        await source.complete(at: 1, with: .success(()))
        let secondCommitted = await secondTask.value
        #expect(secondCommitted)
        #expect(coordinator.rootURL == latestRoot.standardizedFileURL)

        await source.complete(at: 0, with: .success(()))
        let firstCommitted = await firstTask.value

        #expect(!firstCommitted)
        #expect(coordinator.rootURL == latestRoot.standardizedFileURL)
        #expect(
            isolated.defaults.string(forKey: "index-root") == latestRoot.standardizedFileURL.path
        )
    }

    @Test func configurationWindowLeavesScopeUntouchedWhenApplyRootFails() async throws {
        let isolated = try IsolatedDefaults(label: "FloodlightCommittedScope")
        let initialRoot = URL(fileURLWithPath: "/tmp/floodlight-config-good", isDirectory: true)
        let rejectedRoot = URL(fileURLWithPath: "/tmp/floodlight-config-bad", isDirectory: true)
        let acceptedRoot = URL(fileURLWithPath: "/tmp/floodlight-config-next", isDirectory: true)
        let source = GatedScopeSourceSearch(immediateOutcome: .failure(ScopeChangeFailure.denied))
        let coordinator = try makeCoordinator(
            source: source,
            rootURL: initialRoot,
            defaults: isolated.defaults
        )
        var pickedURL: URL? = rejectedRoot
        let controller = FloodlightConfigurationWindowController(
            presentation: .settings,
            activeShortcut: .optionSpace,
            activeClipboardShortcut: .shiftCommandC,
            launchesAtLogin: false,
            rootURL: coordinator.rootURL,
            blocklistStore: coordinator.blocklistStore,
            clipboardStore: .inMemory(),
            selectShortcut: { _, shortcut in .requestedShortcutActive(shortcut) },
            setLaunchAtLogin: { _ in nil },
            chooseScope: {
                await RootPicker.applyPickedRoot(pickedURL, to: coordinator)
            },
            onFinished: {},
            onDismissed: {}
        )

        await controller.handleChooseScope()

        #expect(controller.session.rootURL == initialRoot.standardizedFileURL)
        #expect(coordinator.rootURL == initialRoot.standardizedFileURL)

        await source.setImmediateOutcome(.success(()))
        pickedURL = acceptedRoot
        await controller.handleChooseScope()

        #expect(controller.session.rootURL == acceptedRoot.standardizedFileURL)
        #expect(coordinator.rootURL == acceptedRoot.standardizedFileURL)
    }

    private func makeCoordinator(
        source: GatedScopeSourceSearch,
        rootURL: URL,
        defaults: UserDefaults
    ) throws -> SearchCoordinator {
        let recentDefaults = try IsolatedDefaults(label: "FloodlightScopeRecent")
        let blockDefaults = try IsolatedDefaults(label: "FloodlightScopeBlock")
        return SearchCoordinator(
            sourceSearch: source,
            recentStore: RecentStore(defaults: recentDefaults.defaults),
            blocklistStore: BlocklistStore(defaults: blockDefaults.defaults),
            clipboardSearch: .inMemory(),
            rootURL: rootURL.standardizedFileURL,
            defaults: defaults,
            onDismiss: {}
        )
    }
}

private enum ScopeChangeFailure: LocalizedError {
    case denied

    var errorDescription: String? {
        "Permission denied for selected scope."
    }
}

private actor GatedScopeSourceSearch: SourceSearching {
    private var immediateOutcome: Result<Void, any Error>?
    private var pendingContinuations: [CheckedContinuation<Void, any Error>] = []

    init(immediateOutcome: Result<Void, any Error>? = nil) {
        self.immediateOutcome = immediateOutcome
    }

    func setImmediateOutcome(_ outcome: Result<Void, any Error>?) {
        immediateOutcome = outcome
    }

    func waitForPendingCount(_ expected: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(TestBudget.seconds(2))
        while pendingContinuations.count < expected {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for \(expected) pending scope change(s)")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func complete(at index: Int, with outcome: Result<Void, any Error>) {
        let continuation = pendingContinuations[index]
        switch outcome {
        case .success:
            continuation.resume()
        case let .failure(error):
            continuation.resume(throwing: error)
        }
    }

    func warmUp() async {}

    func search(_ query: String, immediate: Bool) async -> AsyncStream<SearchSnapshot> {
        AsyncStream { continuation in
            continuation.yield(SearchSnapshot(
                candidates: [],
                totalMatches: [:],
                pendingKinds: [],
                isDegraded: false
            ))
            continuation.finish()
        }
    }

    func cancel() async {}

    func trackSelection(of candidateID: SearchItem.ID, selectedURL: URL, for query: String) async {}

    func changeScope(to url: URL) async throws {
        if let immediateOutcome {
            try immediateOutcome.get()
            return
        }
        try await withCheckedThrowingContinuation { continuation in
            pendingContinuations.append(continuation)
        }
    }

    func rebuild() async throws {}
}
