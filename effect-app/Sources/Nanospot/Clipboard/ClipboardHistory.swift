import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Quartz

@MainActor
final class ClipboardHistory {
    static let pollInterval: TimeInterval = 0.5
    static let pruneInterval: TimeInterval = 3_600

    let store: ClipStore
    private let usage: UsageLog
    private let hide: @MainActor () -> Void
    private let pasteboard: NSPasteboard
    private let now: () -> Date
    private let frontmost: @MainActor () -> SourceApp
    private let accessibilityTrusted: () -> Bool
    private let promptAccessibility: () -> Void
    private var lastChangeCount: Int?
    private var pollTimer: Timer?
    private var pruneTimer: Timer?
    private var listeners: [Int: @MainActor (Int64) -> Void] = [:]
    private var nextListener = 0
    private var pasteTarget: NSRunningApplication?
    private var thumbnails: [Int64: NSImage] = [:]
    private lazy var previewSource = PreviewSource()

    convenience init(supportDirectory: URL, usage: UsageLog, hide: @escaping @MainActor () -> Void) {
        self.init(supportDirectory: supportDirectory, usage: usage, hide: hide, pasteboard: .general)
    }

    /// `supportDirectory` is Nanospot's own folder. When the database there does not open,
    /// history lives in memory and pictures in `$TMPDIR`.
    init(
        supportDirectory: URL, usage: UsageLog, hide: @escaping @MainActor () -> Void,
        pasteboard: NSPasteboard, now: @escaping () -> Date = Date.init,
        frontmost: @escaping @MainActor () -> SourceApp = ClipboardHistory.frontmostSource,
        accessibilityTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
        promptAccessibility: @escaping () -> Void = {
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        }
    ) {
        try? FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        let images = supportDirectory.appendingPathComponent("clipboard-images", isDirectory: true)
        if let opened = try? ClipStore(path: supportDirectory.appendingPathComponent("clipboard.sqlite3").path, imagesDirectory: images) {
            store = opened
        } else {
            let fallback = FileManager.default.temporaryDirectory.appendingPathComponent("NanospotClipboardImages", isDirectory: true)
            store = try! ClipStore(path: ":memory:", imagesDirectory: fallback)
        }
        self.usage = usage
        self.hide = hide
        self.pasteboard = pasteboard
        self.now = now
        self.frontmost = frontmost
        self.accessibilityTrusted = accessibilityTrusted
        self.promptAccessibility = promptAccessibility
    }

    static func frontmostSource() -> SourceApp {
        guard let app = NSWorkspace.shared.frontmostApplication else { return .unknown }
        return SourceApp(bundleID: app.bundleIdentifier ?? "", name: app.localizedName ?? "Clipboard")
    }

    var newestID: Int64? { store.newestID }

    func start() {
        guard pollTimer == nil else { return }
        prune()
        captureIfChanged()
        pollTimer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.captureIfChanged() }
        }
        pruneTimer = Timer.scheduledTimer(withTimeInterval: Self.pruneInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.prune() }
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pruneTimer?.invalidate()
        (pollTimer, pruneTimer) = (nil, nil)
    }

    /// Stores what the pasteboard holds when its change count moved. True when anything was stored.
    @discardableResult
    func captureIfChanged() -> Bool {
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return false }
        lastChangeCount = count
        let source = frontmost()
        let captures = ClipCapture.read(pasteboard, source: source)
        guard (try? store.capture(captures, source: source, now: now().timeIntervalSince1970)) == true else { return false }
        notifyChange()
        return true
    }

    func prune() {
        try? store.prune(now: now().timeIntervalSince1970)
        thumbnails.removeAll()
    }

    /// Returns a cancel closure.
    func observeChanges(_ listener: @escaping @MainActor (Int64) -> Void) -> @MainActor () -> Void {
        nextListener += 1
        let id = nextListener
        listeners[id] = listener
        return { [weak self] in self?.listeners.removeValue(forKey: id) }
    }

    private func notifyChange() {
        guard let id = store.newestID else { return }
        for listener in listeners.values { listener(id) }
    }

    func notePasteTarget(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        pasteTarget = app
    }

    var pasteLabel: String {
        guard let target = pasteTarget, !target.isTerminated, let name = target.localizedName, accessibilityTrusted() else { return "Copy" }
        return "Paste to \(name)"
    }

    func list(_ request: BoardRequest) -> BoardReply {
        let (entries, counts) = store.list(query: request.query, kind: request.kind)
        let date = now().timeIntervalSince1970
        return BoardReply(entries: entries.map { $0.clipEntry(now: date) }, counts: counts, pasteLabel: pasteLabel)
    }

    func entry(_ id: Int64) -> HistoryEntry? { store.entry(id) }
    func imageData(_ id: Int64) -> Data? { store.imageData(id) }

    func thumbnail(_ id: Int64) -> NSImage? {
        if let cached = thumbnails[id] { return cached }
        guard let data = store.thumbnail(id), let image = NSImage(data: data) else { return nil }
        if thumbnails.count > 256 { thumbnails.removeAll() }
        thumbnails[id] = image
        return image
    }

    func act(_ request: EntryActionRequest) {
        guard let entry = store.entry(request.id) else { return }
        switch request.action {
        case .paste: paste(entry, query: request.query)
        case .copy:
            copy(entry)
            record(request.query, for: entry)
        case .open:
            guard let url = entry.linkURL ?? entry.filePath.map({ URL(fileURLWithPath: $0) }) else { return }
            record(request.query, for: entry)
            hide()
            NSWorkspace.shared.open(url)
        case .reveal:
            guard let path = entry.filePath else { return }
            record(request.query, for: entry)
            hide()
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        case .pin:
            try? store.togglePin(entry.id, now: now().timeIntervalSince1970)
            notifyChange()
        case .delete:
            try? store.delete(entry.id)
            thumbnails.removeValue(forKey: entry.id)
            notifyChange()
        case .preview: preview(entry)
        case .actions: showActions(for: entry, query: request.query)
        }
    }

    private func record(_ query: String, for entry: HistoryEntry) {
        guard !entry.sensitive else { return }
        usage.recordQuery(query, scope: .clipboard)
    }

    private func copy(_ entry: HistoryEntry) {
        ClipCapture.write(entry, png: entry.kind == .image ? store.imageData(entry.id) : nil, to: pasteboard)
        lastChangeCount = pasteboard.changeCount
    }

    private func paste(_ entry: HistoryEntry, query: String) {
        copy(entry)
        record(query, for: entry)
        guard accessibilityTrusted() else {
            promptAccessibility()
            return
        }
        guard let target = pasteTarget, !target.isTerminated else { return }
        hide()
        target.activate()
        Task { @MainActor in await Self.deliverPaste(to: target) }
    }

    /// Waits up to 40 × 15 ms for `target` to come forward, lets it settle for 80 ms, then posts ⌘V.
    private static func deliverPaste(to target: NSRunningApplication) async {
        func isFront() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier }
        var tries = 0
        while !isFront() {
            tries += 1
            guard tries < 40 else { return }
            try? await Task.sleep(for: .milliseconds(15))
        }
        try? await Task.sleep(for: .milliseconds(80))
        guard isFront(), !IsSecureEventInputEnabled() else { return }
        let source = CGEventSource(stateID: .combinedSessionState)
        let key = CGKeyCode(kVK_ANSI_V)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
            event?.flags = .maskCommand
            event?.post(tap: .cghidEventTap)
        }
    }

    private func preview(_ entry: HistoryEntry) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible { return panel.orderOut(nil) }
        guard let url = previewURL(entry) else { return }
        previewSource.url = url
        panel.dataSource = previewSource
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    private func previewURL(_ entry: HistoryEntry) -> URL? {
        if let path = entry.filePath { return URL(fileURLWithPath: path) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("NanospotPreviews", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url: URL, data: Data?
        if entry.kind == .image {
            url = directory.appendingPathComponent("\(entry.id).png")
            data = store.imageData(entry.id) ?? store.thumbnail(entry.id)
        } else {
            url = directory.appendingPathComponent("\(entry.id).txt")
            data = Data(entry.text.utf8)
        }
        guard let data, (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        return url
    }

    private func showActions(for entry: HistoryEntry, query: String) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ key: String, _ modifiers: NSEvent.ModifierFlags, enabled: Bool = true, _ action: EntryAction) {
            let item = MenuAction.item(title: title, key: key, modifiers: modifiers) { [weak self] in
                self?.act(EntryActionRequest(action: action, id: entry.id, query: query))
            }
            item.isEnabled = enabled
            menu.addItem(item)
        }
        add("Paste", "\r", [], .paste)
        add("Copy", "c", .command, .copy)
        add("Quick Look", " ", [], .preview)
        add("Show in Finder", "r", .command, enabled: entry.filePath != nil, .reveal)
        menu.addItem(.separator())
        add(entry.pinnedAt == nil ? "Pin" : "Unpin", ".", .command, .pin)
        add("Delete", "d", .command, .delete)
        DispatchQueue.main.async {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }
}

private final class PreviewSource: NSObject, QLPreviewPanelDataSource {
    var url: URL?
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { url == nil ? 0 : 1 }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { url as NSURL? }
}

private final class MenuAction: NSObject {
    private let run: @MainActor () -> Void

    private init(_ run: @escaping @MainActor () -> Void) { self.run = run }

    @MainActor
    static func item(title: String, key: String, modifiers: NSEvent.ModifierFlags, run: @escaping @MainActor () -> Void) -> NSMenuItem {
        let target = MenuAction(run)
        let item = NSMenuItem(title: title, action: #selector(fire), keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        item.representedObject = target
        return item
    }

    @MainActor @objc private func fire() { run() }
}
