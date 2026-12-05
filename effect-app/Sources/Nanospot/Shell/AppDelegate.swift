import AppKit
import Carbon.HIToolbox
import EffectSwiftUI

/// The composition root: builds every service and view once and hosts the script in the panel.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let shell = PanelShell()
    private let settings = SettingsWindow()
    private var usage: UsageLog?
    private var engine: SearchEngine?
    private var history: ClipboardHistory?
    private var panel: LauncherPanel?
    private var hotkeys: [Hotkey] = []
    private var statusItem: NSStatusItem?
    private var guide: FullDiskAccessGuide?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let support = Self.supportDirectory()
        let usage = UsageLog(file: support.appendingPathComponent("usage.json"))
        let hide: @MainActor () -> Void = { [shell] in shell.hide() }
        let engine = SearchEngine(usage: usage, supportDirectory: support, hide: hide)
        let history = ClipboardHistory(supportDirectory: support, usage: usage, hide: hide)
        history.start()
        self.usage = usage
        self.engine = engine
        self.history = history

        shell.notePasteTarget = { [weak history] app in history?.notePasteTarget(app) }
        shell.openSettings = { [settings] in settings.open() }
        let services = [searchService(engine: engine, usage: usage), webService(), clipboardService(history: history), shell.service()]
        let registrations = panelViews() + clipboardViews(history: history)
        let panel = LauncherPanel(content: EffectSwiftUISurface(script: Self.loadScript(), registrations: registrations, services: services))
        shell.attach(panel)
        self.panel = panel

        registerHotkeys()
        installStatusItem()
        Settings.registerAtFirstLaunch()

        if FullDiskAccess.granted {
            engine.rebuildIndex()
            shell.show(.search)
        } else {
            let guide = FullDiskAccessGuide { [weak engine] in engine?.rebuildIndex() }
            guide.start()
            self.guide = guide
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        shell.show(.search)
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        history?.stop()
        shell.detach()
    }

    private func registerHotkeys() {
        let search = Hotkey(id: 1, keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey)) { [shell] in shell.hotkey(.search) }
        let board = Hotkey(id: 2, keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(optionKey | shiftKey)) { [shell] in shell.hotkey(.board) }
        if search == nil { NSLog("Nanospot: cannot register ⌥Space") }
        if board == nil { NSLog("Nanospot: cannot register ⌥⇧C") }
        hotkeys = [search, board].compactMap { $0 }
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Nanospot")
        let menu = NSMenu()
        menu.addItem(MenuAction.item("Search Files and Apps") { [shell] in shell.show(.search) })
        menu.addItem(MenuAction.item("Clipboard History") { [shell] in shell.show(.board) })
        menu.addItem(.separator())
        menu.addItem(MenuAction.item("Settings…", key: ",") { [settings] in settings.open() })
        menu.addItem(NSMenuItem(title: "Quit Nanospot", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item
    }

    private static func supportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = base.appendingPathComponent("Nanospot", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            NSLog("Nanospot: cannot create %@: %@", directory.path, error.localizedDescription)
        }
        return directory
    }

    private static func loadScript() -> String {
        let bundled = Bundle.main.url(forResource: "nanospot", withExtension: "js")
        let development = ProcessInfo.processInfo.environment["NANOSPOT_SCRIPT"].map { URL(fileURLWithPath: $0) }
        guard let url = bundled ?? development, let script = try? String(contentsOf: url, encoding: .utf8) else {
            fatalError("Nanospot: no nanospot.js in the bundle and NANOSPOT_SCRIPT is unset or unreadable")
        }
        precondition(!script.isEmpty)
        return script
    }
}

/// An `NSMenuItem` that runs a closure. The item retains its action object.
private final class MenuAction: NSObject {
    private let run: @MainActor () -> Void

    private init(_ run: @escaping @MainActor () -> Void) { self.run = run }

    @MainActor
    static func item(_ title: String, key: String = "", run: @escaping @MainActor () -> Void) -> NSMenuItem {
        let action = MenuAction(run)
        let item = NSMenuItem(title: title, action: #selector(runAction), keyEquivalent: key)
        item.target = action
        item.representedObject = action
        return item
    }

    @objc private func runAction() { MainActor.assumeIsolated { run() } }
}
