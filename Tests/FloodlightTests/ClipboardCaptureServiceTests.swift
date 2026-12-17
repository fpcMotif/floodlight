import AppKit
import FloodlightEngine
import FloodlightTestSupport
import Foundation
import Testing
@testable import Floodlight

@MainActor
final class ScriptedPasteboardObserver: PasteboardObserving {
    var changeCount: Int = 0
    var pasteboardTypes: [NSPasteboard.PasteboardType]?
    var stringValues: [NSPasteboard.PasteboardType: String] = [:]
    var capturedFilePaths: [String] = []
    var capturedPNGData: Data?
    var capturedTIFFData: Data?
    var frontmostApplicationBundleIdentifier: String?

    func setContents(
        string: String?,
        types: [NSPasteboard.PasteboardType] = [.string],
        filePaths: [String] = [],
        pngData: Data? = nil,
        tiffData: Data? = nil,
        bundleID: String? = nil,
        bumpChangeCount: Bool = true
    ) {
        if bumpChangeCount {
            changeCount += 1
        }
        pasteboardTypes = types
        stringValues.removeAll()
        if let string {
            stringValues[.string] = string
        }
        capturedFilePaths = filePaths
        capturedPNGData = pngData
        capturedTIFFData = tiffData
        frontmostApplicationBundleIdentifier = bundleID
    }

    func string(forType type: NSPasteboard.PasteboardType) -> String? {
        stringValues[type]
    }

    func filePaths() -> [String] {
        capturedFilePaths
    }

    func pngData() -> Data? {
        capturedPNGData
    }

    func tiffData() -> Data? {
        capturedTIFFData
    }
}

@MainActor
struct ClipboardCaptureServiceTests {
    private struct Harness {
        let service: ClipboardCaptureService
        let store: ClipboardHistoryStore
        let observer: ScriptedPasteboardObserver
        let exclusions: ClipboardExclusionStore
    }

    private func makeHarness(
        initialText: String? = nil,
        excludedBundleIDs: [String] = []
    ) -> Harness {
        let store = ClipboardHistoryStore.inMemory()
        let observer = ScriptedPasteboardObserver()
        if let initialText {
            observer.setContents(string: initialText)
        }
        let defaults = UserDefaults(suiteName: "test-exclusions-\(UUID().uuidString)")!
        let exclusions = ClipboardExclusionStore(defaults: defaults)
        for bundleID in excludedBundleIDs {
            exclusions.exclude(bundleID: bundleID)
        }
        let service = ClipboardCaptureService(
            store: store,
            observer: observer,
            exclusions: exclusions,
            defaults: defaults
        )
        return Harness(
            service: service,
            store: store,
            observer: observer,
            exclusions: exclusions
        )
    }

    @Test func pollDoesNothingWhenChangeCountIsUnchanged() {
        let harness = makeHarness(initialText: "Initial content")
        // Service starts initialized to observer's current changeCount
        harness.service.poll()

        #expect(harness.store.isEmpty)
    }

    @Test func pollRecordsNormalCopy() {
        let harness = makeHarness()

        harness.observer.setContents(string: "Copied from Notes", bundleID: "com.apple.Notes")
        harness.service.poll()

        #expect(harness.store.count == 1)
        let entry = harness.store.mostRecentEntry
        #expect(entry?.text == "Copied from Notes")
        #expect(entry?.sourceAppBundleID == "com.apple.Notes")
    }

    /// Classification is the last step of the capture pass: what was copied
    /// is decided once, here, and every consumer reads the stored answer.
    @Test func pollRecordsWhatTheCopiedTextIsAlongsideIt() {
        let harness = makeHarness()

        harness.observer.setContents(string: "{\"name\": \"floodlight\", \"version\": 1}")
        harness.service.poll()
        #expect(harness.store.mostRecentEntry?.textContent == .code(language: "JSON"))

        harness.observer.setContents(string: "https://www.example.org/docs")
        harness.service.poll()
        #expect(harness.store.mostRecentEntry?.textContent == .link(domain: "example.org"))

        harness.observer.setContents(string: "Copied from Notes")
        harness.service.poll()
        #expect(harness.store.mostRecentEntry?.textContent == .plain)
    }

    @Test func pollSkipsOwnWriteMarkerType() {
        let harness = makeHarness()

        harness.observer.setContents(
            string: "Floodlight activation copy",
            types: [.string, .floodlightOwnWrite]
        )
        harness.service.poll()

        #expect(harness.store.isEmpty, "own-write copies must not enter history")
    }

    @Test func pollSkipsConcealedTransientAndSensitiveTypes() {
        let harness = makeHarness()

        // ConcealedType (password managers)
        harness.observer.setContents(
            string: "super-secret-password-1",
            types: [.string, NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")]
        )
        harness.service.poll()
        #expect(harness.store.isEmpty)

        // TransientType
        harness.observer.setContents(
            string: "super-secret-password-2",
            types: [.string, NSPasteboard.PasteboardType("org.nspasteboard.TransientType")]
        )
        harness.service.poll()
        #expect(harness.store.isEmpty)

        // com.apple.is-sensitive
        harness.observer.setContents(
            string: "super-secret-password-3",
            types: [.string, NSPasteboard.PasteboardType("com.apple.is-sensitive")]
        )
        harness.service.poll()
        #expect(harness.store.isEmpty)
    }

    @Test func pollSkipsAutoGeneratedAndLegacyPrivacyMarkerTypes() {
        let harness = makeHarness()
        let markers = [
            "org.nspasteboard.AutoGeneratedType",
            "com.agilebits.onepassword",
            "de.petermaurer.TransientPasteboardType",
            "com.typeit4me.clipping",
            "Pasteboard generator type",
        ]

        for (index, marker) in markers.enumerated() {
            harness.observer.setContents(
                string: "secret-marker-\(index)",
                types: [.string, NSPasteboard.PasteboardType(marker)]
            )
            harness.service.poll()
            #expect(harness.store.isEmpty, "marker \(marker) must not enter history")
        }
    }

    @Test func pollSkipsWhenPrivacyMarkerAppearsOnNonFirstPasteboardItem() {
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("FloodlightMultiItemPrivacy-\(UUID().uuidString)")
        )
        defer { pasteboard.releaseGlobally() }

        pasteboard.clearContents()
        let observer = AppKitPasteboardObserver(pasteboard: pasteboard)
        #expect(observer.pasteboardTypes == nil)

        let defaults = UserDefaults(suiteName: "test-multi-item-\(UUID().uuidString)")!
        let exclusions = ClipboardExclusionStore(defaults: defaults)
        let store = ClipboardHistoryStore.inMemory()
        let service = ClipboardCaptureService(
            store: store,
            observer: observer,
            exclusions: exclusions,
            defaults: defaults
        )

        let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let firstItem = NSPasteboardItem()
        #expect(firstItem.setString("secret-on-first-item", forType: .string))
        let secondItem = NSPasteboardItem()
        #expect(secondItem.setData(Data(), forType: concealedType))

        pasteboard.clearContents()
        #expect(pasteboard.writeObjects([firstItem, secondItem]))
        #expect(observer.pasteboardTypes?.contains(concealedType) == true)

        service.poll()
        #expect(store.isEmpty)

        let normalItem = NSPasteboardItem()
        #expect(normalItem.setString("normal-copy", forType: .string))
        pasteboard.clearContents()
        #expect(pasteboard.writeObjects([normalItem]))

        service.poll()
        #expect(store.count == 1)
        #expect(store.mostRecentEntry?.text == "normal-copy")
    }

    @Test func exclusionStoreSeedsDefaultPasswordManagersOnFreshDefaults() {
        let defaults = UserDefaults(suiteName: "test-defaults-\(UUID().uuidString)")!
        let exclusions = ClipboardExclusionStore(defaults: defaults)
        let expected = ClipboardExclusionStore.defaultExcludedBundleIDs

        #expect(Set(exclusions.excludedBundleIDs) == expected)
        for bundleID in expected {
            #expect(exclusions.isExcluded(bundleID: bundleID))
        }
    }

    @Test func exclusionStorePersistsRemovalOfDefaultExclusionsAcrossReloads() {
        let defaults = UserDefaults(suiteName: "test-removal-\(UUID().uuidString)")!
        let initial = ClipboardExclusionStore(defaults: defaults)
        let removedBundleID = "com.1password.1password"

        initial.unexclude(bundleID: removedBundleID)
        let afterSingleRemoval = ClipboardExclusionStore(defaults: defaults)
        var expected = ClipboardExclusionStore.defaultExcludedBundleIDs
        expected.remove(removedBundleID)
        #expect(!afterSingleRemoval.isExcluded(bundleID: removedBundleID))
        #expect(Set(afterSingleRemoval.excludedBundleIDs) == expected)

        for bundleID in afterSingleRemoval.excludedBundleIDs {
            afterSingleRemoval.unexclude(bundleID: bundleID)
        }
        let afterRemovingAll = ClipboardExclusionStore(defaults: defaults)
        #expect(afterRemovingAll.excludedBundleIDs.isEmpty)
    }

    @Test func exclusionStorePreservesExistingCustomExclusionsAcrossReloads() throws {
        let defaults = UserDefaults(suiteName: "test-custom-\(UUID().uuidString)")!
        let encoded = try JSONEncoder().encode(["com.example.custom"])
        defaults.set(encoded, forKey: "clipboard-exclusions-v1")

        let reloaded = ClipboardExclusionStore(defaults: defaults)
        #expect(reloaded.excludedBundleIDs == ["com.example.custom"])
        #expect(!reloaded.isExcluded(bundleID: "com.1password.1password"))
    }

    @Test func pollSkipsExcludedApplication() {
        let harness = makeHarness(excludedBundleIDs: ["com.1password.1password"])

        harness.observer.setContents(
            string: "Excluded app content",
            bundleID: "com.1password.1password"
        )
        harness.service.poll()

        #expect(harness.store.isEmpty, "content from excluded bundle ID must be skipped")

        // Allowed app still records
        harness.observer.setContents(
            string: "Allowed app content",
            bundleID: "com.apple.Safari"
        )
        harness.service.poll()
        #expect(harness.store.count == 1)
        #expect(harness.store.mostRecentEntry?.text == "Allowed app content")
    }

    @Test func pollSkipsOversizedText() {
        let harness = makeHarness()
        let huge = String(repeating: "x", count: 32_001)

        harness.observer.setContents(string: huge)
        harness.service.poll()

        #expect(harness.store.isEmpty)
    }

    @Test func pollCollapsesConsecutiveDuplicates() {
        let harness = makeHarness()

        harness.observer.setContents(string: "Same copy")
        harness.service.poll()
        #expect(harness.store.count == 1)

        // Same text with bumped changeCount
        harness.observer.setContents(string: "Same copy")
        harness.service.poll()
        #expect(harness.store.count == 1)
    }

    @Test func sessionResignPausesAndResumeReBaselinesChangeCount() {
        let harness = makeHarness()

        harness.service.pause()

        // Copy happened while session was inactive
        harness.observer.setContents(string: "Inactive session copy")
        harness.service.poll()
        #expect(harness.store.isEmpty, "paused service must not record")

        // Resume re-baselines changeCount
        harness.service.resume()
        harness.service.poll()
        #expect(harness.store.isEmpty, "copies made while inactive must not be recorded on resume")

        // Next copy after resume records normally
        harness.observer.setContents(string: "Active copy")
        harness.service.poll()
        #expect(harness.store.count == 1)
        #expect(harness.store.mostRecentEntry?.text == "Active copy")
    }

    @Test func pollRecordsCopiedFileReferencesAsFileEntries() {
        let harness = makeHarness()
        let path = "/Users/f/Documents/Invoices/Invoice_2026.pdf"

        harness.observer.setContents(
            string: path,
            types: [.fileURL, NSPasteboard.PasteboardType("NSFilenamesPboardType")],
            filePaths: [path],
            bundleID: "com.apple.finder"
        )
        harness.service.poll()

        #expect(harness.store.count == 1)
        let entry = harness.store.mostRecentEntry
        #expect(entry?.kind == .file)
        #expect(entry?.text == path)
        #expect(entry?.sourceAppBundleID == "com.apple.finder")
    }

    @Test func pollCanonicalizesFileURLsAndRelativePaths() {
        let harness = makeHarness()

        harness.observer.setContents(
            string: nil,
            types: [.fileURL],
            filePaths: ["file:///Users/f/Movies/ProductDemo_4K.mov"]
        )
        harness.service.poll()

        #expect(harness.store.mostRecentEntry?.kind == .file)
        #expect(harness.store.mostRecentEntry?.text == "/Users/f/Movies/ProductDemo_4K.mov")
    }

    @Test func pollRecordsEachCopiedFileAsItsOwnEntry() {
        let harness = makeHarness()

        harness.observer.setContents(
            string: nil,
            types: [NSPasteboard.PasteboardType("NSFilenamesPboardType")],
            filePaths: [
                "/Users/f/Documents/Invoice_2026.pdf",
                "/Users/f/devv/floodlight",
            ]
        )
        harness.service.poll()

        #expect(harness.store.count == 2)
        #expect(harness.store.search(query: "").map(\.text) == [
            "/Users/f/devv/floodlight",
            "/Users/f/Documents/Invoice_2026.pdf",
        ])
        #expect(harness.store.search(query: "").allSatisfy { $0.kind == .file })
    }

    @Test func pollPrefersFileReferencesOverPlainTextWhenBothArePresent() {
        let harness = makeHarness()
        let path = "/Users/f/Documents/Invoice_2026.pdf"

        harness.observer.setContents(
            string: path,
            types: [.string, .fileURL],
            filePaths: [path]
        )
        harness.service.poll()

        #expect(harness.store.count == 1)
        #expect(harness.store.mostRecentEntry?.kind == .file)
        #expect(harness.store.mostRecentEntry?.text == path)
    }

    @Test func pollSkipsOwnWriteAndExcludedAppsForFileCopies() {
        let harness = makeHarness(excludedBundleIDs: ["com.1password.1password"])
        let path = "/Users/f/secret.pdf"

        harness.observer.setContents(
            string: nil,
            types: [.fileURL, .floodlightOwnWrite],
            filePaths: [path]
        )
        harness.service.poll()
        #expect(harness.store.isEmpty)

        harness.observer.setContents(
            string: nil,
            types: [.fileURL],
            filePaths: [path],
            bundleID: "com.1password.1password"
        )
        harness.service.poll()
        #expect(harness.store.isEmpty)
    }

    @Test func pollRecordsCopiedPNGAsImageEntryWithThumbnailAndDimensions() throws {
        let harness = makeHarness()
        let png = try ClipboardCaptureImageFixtures.png(width: 32, height: 16)

        harness.observer.setContents(
            string: nil,
            types: [.png],
            pngData: png,
            bundleID: "com.apple.screencapture"
        )
        harness.service.poll()

        let entry = try #require(harness.store.mostRecentEntry)
        #expect(entry.kind == .image)
        #expect(entry.image?.width == 32)
        #expect(entry.image?.height == 16)
        #expect(entry.image?.byteCount == png.count)
        #expect(entry.sourceAppBundleID == "com.apple.screencapture")
        let thumbnail = try #require(entry.image?.thumbnailPNGData)
        #expect(!thumbnail.isEmpty)
        let thumbnailRep = try #require(NSBitmapImageRep(data: thumbnail))
        let thumbnailPixels = ClipboardImageCapture.thumbnailPointSize
            * ClipboardImageCapture.thumbnailScale
        #expect(thumbnailRep.pixelsWide == thumbnailPixels)
        #expect(thumbnailRep.pixelsHigh == thumbnailPixels)
        #expect(harness.store.imageData(for: entry.id)?.png == png)
    }

    @Test func pollRecordsTIFFWhenPNGIsAbsent() throws {
        let harness = makeHarness()
        let tiff = try ClipboardCaptureImageFixtures.tiff(width: 24, height: 12)

        harness.observer.setContents(
            string: nil,
            types: [.tiff],
            tiffData: tiff
        )
        harness.service.poll()

        let entry = try #require(harness.store.mostRecentEntry)
        #expect(entry.kind == .image)
        #expect(entry.image?.width == 24)
        #expect(entry.image?.height == 12)
        #expect(harness.store.imageData(for: entry.id)?.tiff == tiff)
        #expect(harness.store.imageData(for: entry.id)?.png == nil)
    }

    @Test func pollSkipsImagesExceeding15MB() {
        let harness = makeHarness()
        let oversized = Data(repeating: 0x33, count: ClipboardHistoryStore.maxImageByteCount + 1)

        harness.observer.setContents(
            string: nil,
            types: [.png],
            pngData: oversized
        )
        harness.service.poll()

        #expect(harness.store.isEmpty)
    }

    @Test func pollKeepsTheValidRepresentationWhenTheOtherExceeds15MB() throws {
        let harness = makeHarness()
        let tiff = try ClipboardCaptureImageFixtures.tiff(width: 16, height: 8)
        let oversized = Data(repeating: 0x33, count: ClipboardHistoryStore.maxImageByteCount + 1)

        harness.observer.setContents(
            string: nil,
            types: [.png, .tiff],
            pngData: oversized,
            tiffData: tiff
        )
        harness.service.poll()

        let entry = try #require(harness.store.mostRecentEntry)
        #expect(entry.kind == .image)
        #expect(harness.store.imageData(for: entry.id)?.png == nil)
        #expect(harness.store.imageData(for: entry.id)?.tiff == tiff)
    }

    @Test func pollPrefersFileReferencesOverImageDataWhenBothArePresent() {
        let harness = makeHarness()
        let path = "/Users/f/Pictures/shot.png"

        harness.observer.setContents(
            string: nil,
            types: [.fileURL, .png],
            filePaths: [path],
            pngData: Data(repeating: 0xAB, count: 64)
        )
        harness.service.poll()

        #expect(harness.store.count == 1)
        #expect(harness.store.mostRecentEntry?.kind == .file)
        #expect(harness.store.mostRecentEntry?.text == path)
    }

    @Test func pollSkipsOwnWriteAndExcludedAppsForImageCopies() throws {
        let harness = makeHarness(excludedBundleIDs: ["com.1password.1password"])
        let png = try ClipboardCaptureImageFixtures.png(width: 8, height: 8)

        harness.observer.setContents(
            string: nil,
            types: [.png, .floodlightOwnWrite],
            pngData: png
        )
        harness.service.poll()
        #expect(harness.store.isEmpty)

        harness.observer.setContents(
            string: nil,
            types: [.png],
            pngData: png,
            bundleID: "com.1password.1password"
        )
        harness.service.poll()
        #expect(harness.store.isEmpty)
    }

    @Test func retentionRoundTripsForever() {
        let harness = makeHarness()

        harness.service.retention = .forever

        #expect(harness.service.retention == .forever)
    }

    /// The other direction. Without it, a getter that answered `.forever` for
    /// every stored value — pruning silently off for everyone — still passes.
    @Test func retentionRoundTripsDays() {
        let harness = makeHarness()

        harness.service.retention = .days(7)

        #expect(harness.service.retention == .days(7))
    }

    @Test func retentionFallsBackToThirtyDaysWhenUnset() {
        let harness = makeHarness()

        #expect(harness.service.retention == .days(30))
    }

    /// What `pruneOnSchedule` hands the store, asserted without the scheduling.
    /// The timer only decides *when* this runs; the retention decides what it
    /// does, so driving the prune directly is the whole claim — and it holds
    /// with no Timer, no NSWorkspace observers and no sleep to race.
    @Test func pruningWithAForeverRetentionKeepsEntriesOlderThanAnyWindow() {
        let harness = makeHarness()
        harness.store.record(text: "Keep me", date: .now.addingTimeInterval(-60 * 86_400))
        harness.service.retention = .forever

        harness.store.prune(retention: harness.service.retention)

        #expect(harness.store.count == 1)
        #expect(harness.store.mostRecentEntry?.text == "Keep me")
    }
}

private enum ClipboardCaptureImageFixtures {
    static func png(width: Int, height: Int) throws -> Data {
        try data(width: width, height: height, type: .png)
    }

    static func tiff(width: Int, height: Int) throws -> Data {
        try data(width: width, height: height, type: .tiff)
    }

    private static func data(
        width: Int,
        height: Int,
        type: NSBitmapImageRep.FileType
    ) throws -> Data {
        let representation = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        representation.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: representation)
        NSColor.red.setFill()
        NSBezierPath.fill(NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        return try #require(representation.representation(using: type, properties: [:]))
    }
}
