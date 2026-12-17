import Foundation
import Testing
@testable import Floodlight

/// Who Return pastes into (#66): the app that was frontmost at summon, never
/// Floodlight itself, and the previous target while Floodlight has kept the
/// front since it last hid.
@MainActor
struct PasteTargetDeliveryTests {
    private final class DeliveryHarness {
        let target: PasteTargetDelivery.Target
        var running: PasteTargetDelivery.ApplicationSnapshot?
        var frontmost: PasteTargetDelivery.ApplicationSnapshot?
        var isTrusted = true
        var isSecureInputEnabled = false
        var activateCount = 0
        var sleepDurations: [Duration] = []
        var postCount = 0
        var onSleep: (@MainActor (Duration) async throws -> Void)?

        init(
            target: PasteTargetDelivery.Target,
            snapshot: PasteTargetDelivery.ApplicationSnapshot
        ) {
            self.target = target
            running = snapshot
            frontmost = snapshot
        }

        func makeDelivery() -> PasteTargetDelivery {
            PasteTargetDelivery(
                initialTarget: target,
                isAccessibilityTrusted: { [weak self] in self?.isTrusted ?? false },
                runningApplication: { [weak self] pid in
                    guard let running = self?.running, running.processIdentifier == pid else {
                        return nil
                    }
                    return running
                },
                frontmostApplication: { [weak self] in self?.frontmost },
                activateApplication: { [weak self] _ in self?.activateCount += 1 },
                isSecureEventInputEnabled: { [weak self] in self?.isSecureInputEnabled ?? false },
                sleep: { [weak self] duration in
                    self?.sleepDurations.append(duration)
                    if let onSleep = self?.onSleep {
                        try await onSleep(duration)
                    }
                },
                postCommandV: { [weak self] in
                    self?.postCount += 1
                    return true
                }
            )
        }
    }

    private let launchDate = Date(timeIntervalSince1970: 1_700_000_000)
    private let ghostty = PasteTargetDelivery.Target(name: "Ghostty", processIdentifier: 4_242)
    private let zed = PasteTargetDelivery.Target(name: "Zed", processIdentifier: 5_151)
    private let ownProcessIdentifier: pid_t = 99

    private var identifiedGhostty: PasteTargetDelivery.Target {
        PasteTargetDelivery.Target(
            name: "Ghostty",
            processIdentifier: 4_242,
            bundleIdentifier: "com.mitchellh.ghostty",
            launchDate: launchDate
        )
    }

    private var ghosttySnapshot: PasteTargetDelivery.ApplicationSnapshot {
        PasteTargetDelivery.ApplicationSnapshot(
            processIdentifier: 4_242,
            bundleIdentifier: "com.mitchellh.ghostty",
            launchDate: launchDate
        )
    }

    private var zedSnapshot: PasteTargetDelivery.ApplicationSnapshot {
        PasteTargetDelivery.ApplicationSnapshot(
            processIdentifier: 5_151,
            bundleIdentifier: "dev.zed.Zed",
            launchDate: launchDate
        )
    }

    @Test func aForeignFrontmostApplicationBecomesTheTarget() {
        #expect(PasteTargetDelivery.resolveTarget(
            frontmost: ghostty,
            ownProcessIdentifier: ownProcessIdentifier,
            previous: zed,
            previousIsRunning: true
        ) == ghostty)
    }

    @Test func floodlightItselfKeepsTheRunningPreviousTarget() {
        let floodlight = PasteTargetDelivery.Target(
            name: "Floodlight",
            processIdentifier: ownProcessIdentifier
        )
        #expect(PasteTargetDelivery.resolveTarget(
            frontmost: floodlight,
            ownProcessIdentifier: ownProcessIdentifier,
            previous: zed,
            previousIsRunning: true
        ) == zed)
        #expect(PasteTargetDelivery.resolveTarget(
            frontmost: floodlight,
            ownProcessIdentifier: ownProcessIdentifier,
            previous: zed,
            previousIsRunning: false
        ) == nil)
    }

    @Test func noFrontmostApplicationAndNoPreviousTargetMeansNoTarget() {
        #expect(PasteTargetDelivery.resolveTarget(
            frontmost: nil,
            ownProcessIdentifier: ownProcessIdentifier,
            previous: nil,
            previousIsRunning: false
        ) == nil)
    }

    @Test func identityMatchesRunningProcessWithCapturedMetadata() {
        let target = identifiedGhostty
        #expect(PasteTargetDelivery.matches(ghosttySnapshot, target: target))

        let terminated = PasteTargetDelivery.ApplicationSnapshot(
            processIdentifier: 4_242,
            bundleIdentifier: "com.mitchellh.ghostty",
            launchDate: launchDate,
            isTerminated: true
        )
        #expect(!PasteTargetDelivery.matches(terminated, target: target))

        let wrongBundle = PasteTargetDelivery.ApplicationSnapshot(
            processIdentifier: 4_242,
            bundleIdentifier: "com.apple.Terminal",
            launchDate: launchDate
        )
        #expect(!PasteTargetDelivery.matches(wrongBundle, target: target))

        let wrongLaunchDate = PasteTargetDelivery.ApplicationSnapshot(
            processIdentifier: 4_242,
            bundleIdentifier: "com.mitchellh.ghostty",
            launchDate: launchDate.addingTimeInterval(5)
        )
        #expect(!PasteTargetDelivery.matches(wrongLaunchDate, target: target))

        let missingMetadata = PasteTargetDelivery.ApplicationSnapshot(processIdentifier: 4_242)
        #expect(!PasteTargetDelivery.matches(missingMetadata, target: target))
    }

    @Test func identitySkipsOptionalFieldsWhenOmittedAtCapture() {
        let target = PasteTargetDelivery.Target(name: "Helper", processIdentifier: 4_242)
        #expect(PasteTargetDelivery.matches(ghosttySnapshot, target: target))
        #expect(PasteTargetDelivery.matches(
            PasteTargetDelivery.ApplicationSnapshot(processIdentifier: 4_242),
            target: target
        ))
        #expect(!PasteTargetDelivery.matches(zedSnapshot, target: target))
    }

    @Test func deliverPostsCommandVWhenGuardsHoldAfterSettleDelay() async {
        let harness = DeliveryHarness(target: identifiedGhostty, snapshot: ghosttySnapshot)
        let delivery = harness.makeDelivery()

        await delivery.deliver()

        #expect(harness.activateCount == 0)
        #expect(harness.sleepDurations == [.milliseconds(80)])
        #expect(harness.postCount == 1)
    }

    @Test func deliverAbortsWhenFocusChangesDuringSettleDelay() async {
        let harness = DeliveryHarness(target: identifiedGhostty, snapshot: ghosttySnapshot)
        let otherApp = zedSnapshot
        harness.onSleep = { _ in
            harness.frontmost = otherApp
        }
        let delivery = harness.makeDelivery()

        await delivery.deliver()

        #expect(harness.postCount == 0)
    }

    @Test func deliverAbortsWhenSecureInputActivatesDuringSettleDelay() async {
        let harness = DeliveryHarness(target: identifiedGhostty, snapshot: ghosttySnapshot)
        harness.onSleep = { _ in
            harness.isSecureInputEnabled = true
        }
        let delivery = harness.makeDelivery()

        await delivery.deliver()

        #expect(harness.postCount == 0)
    }

    @Test func deliverAbortsWhenTargetExitsDuringSettleDelay() async {
        let harness = DeliveryHarness(target: identifiedGhostty, snapshot: ghosttySnapshot)
        harness.onSleep = { _ in
            harness.running = nil
        }
        let delivery = harness.makeDelivery()

        await delivery.deliver()

        #expect(harness.postCount == 0)
    }

    @Test func deliverAbortsWhenProcessIdentityChangesDuringSettleDelay() async {
        let harness = DeliveryHarness(target: identifiedGhostty, snapshot: ghosttySnapshot)
        let reusedPID = PasteTargetDelivery.ApplicationSnapshot(
            processIdentifier: 4_242,
            bundleIdentifier: "com.other.App",
            launchDate: launchDate.addingTimeInterval(10)
        )
        harness.onSleep = { _ in
            harness.running = reusedPID
            harness.frontmost = reusedPID
        }
        let delivery = harness.makeDelivery()

        await delivery.deliver()

        #expect(harness.postCount == 0)
    }

    @Test func deliverAbortsWhenSleepThrowsCancellation() async {
        let harness = DeliveryHarness(target: identifiedGhostty, snapshot: ghosttySnapshot)
        harness.onSleep = { _ in
            throw CancellationError()
        }
        let delivery = harness.makeDelivery()

        await delivery.deliver()

        #expect(harness.postCount == 0)
    }

    @Test func deliverAbortsWhenTaskIsCancelledDuringSettleDelay() async {
        let harness = DeliveryHarness(target: identifiedGhostty, snapshot: ghosttySnapshot)
        harness.onSleep = { _ in
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let delivery = harness.makeDelivery()

        await Task {
            await delivery.deliver()
        }.value

        #expect(harness.postCount == 0)
    }
}
