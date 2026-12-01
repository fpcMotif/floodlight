import AppKit
import EffectSwiftUI
import Quartz

/// Owns the launcher panel's presence and the `shell` service the script drives it through.
@MainActor
final class PanelShell {
    static let retentionKey = "sessionRetentionSeconds"
    static let defaultRetention: Double = 300

    var notePasteTarget: (NSRunningApplication?) -> Void = { _ in }
    var openSettings: () -> Void = {}

    private(set) var mode: PanelMode = .search
    private(set) var visible = false
    private var panel: LauncherPanel?
    private var expanded = false
    private var field = FieldState(mode: .search, empty: true, completing: false)
    private var presenceListeners: [Int: NativeAppService.Emit] = [:]
    private var keyListeners: [Int: NativeAppService.Emit] = [:]
    private var nextListener = 0
    private var keyMonitor: Any?

    func attach(_ panel: LauncherPanel) {
        precondition(self.panel == nil)
        self.panel = panel
        panel.alphaValue = 0
        panel.onResignKey = { [weak self] in self?.focusLost() }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let swallowed = MainActor.assumeIsolated { self?.swallow(event) ?? false }
            return swallowed ? nil : event
        }
    }

    func detach() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    func hotkey(_ hotkey: PanelMode) {
        let key = panel?.isKeyWindow ?? false
        switch PanelToggle.outcome(visible: visible, key: key, showing: mode, hotkey: hotkey) {
        case .hide: hide()
        case .show(let mode): show(mode)
        case .front(let mode): bringToFront(mode)
        }
    }

    func show(_ mode: PanelMode) {
        guard !visible else { return bringToFront(mode) }
        guard let panel else { preconditionFailure("show before attach") }
        notePasteTarget(NSWorkspace.shared.frontmostApplication)
        visible = true
        self.mode = mode
        emitPresence(PresenceEvent(kind: .summon, mode: mode, retention: Self.retention))
        place(panel)
        panel.alphaValue = 1
        panel.makeKeyAndOrderFront(nil)
        assert(visible)
    }

    func hide() {
        guard visible, let panel else { return }
        visible = false
        emitPresence(PresenceEvent(kind: .hidden, mode: nil, retention: nil))
        panel.alphaValue = 0
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.visible else { return }
            panel.orderOut(nil)
        }
        assert(!visible)
    }

    func setExpanded(_ expanded: Bool) {
        self.expanded = expanded
        guard visible, let panel else { return }
        let screen = panel.screen ?? NSScreen.underPointer
        guard let screen else { return }
        let height = PanelPlacement.height(expanded: expanded)
        panel.setFrame(PanelPlacement.resized(panel.frame, height: height, visible: screen.visibleFrame), display: true)
    }

    private func bringToFront(_ mode: PanelMode) {
        guard let panel else { preconditionFailure("show before attach") }
        assert(visible)
        self.mode = mode
        emitPresence(PresenceEvent(kind: .summon, mode: mode, retention: Self.retention))
        place(panel)
        panel.makeKeyAndOrderFront(nil)
    }

    private func place(_ panel: LauncherPanel) {
        guard let screen = NSScreen.underPointer else { return }
        let height = PanelPlacement.height(expanded: expanded)
        panel.setFrame(PanelPlacement.frame(visible: screen.visibleFrame, height: height), display: true)
    }

    private func focusLost() {
        let quickLookOpen = QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
        if visible, !quickLookOpen { hide() }
    }

    private func swallow(_ event: NSEvent) -> Bool {
        guard let panel, visible, event.window === panel, panel.isKeyWindow else { return false }
        if let editor = panel.firstResponder as? NSTextView, editor.hasMarkedText() { return false }
        var modifiers: KeyRouting.Modifiers = []
        let flags = event.modifierFlags
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.control) { modifiers.insert(.control) }
        guard let key = KeyRouting.event(keyCode: event.keyCode, modifiers: modifiers, field: field),
              let value = try? shellJSON(key) else { return false }
        for emit in keyListeners.values { emit(.value(value)) }
        return true
    }

    private func emitPresence(_ event: PresenceEvent) {
        guard let value = try? shellJSON(event) else { preconditionFailure("PresenceEvent must encode") }
        for emit in presenceListeners.values { emit(.value(value)) }
    }

    private static var retention: Double {
        UserDefaults.standard.object(forKey: retentionKey) as? Double ?? defaultRetention
    }

    func service() -> NativeAppService {
        NativeAppService("shell") { [unowned self] in
            NativeAppService.Endpoint(call: { method, input in
                switch method {
                case "field": self.field = try shellDecode(FieldState.self, from: input)
                case "hide": self.hide()
                case "settings":
                    self.hide()
                    self.openSettings()
                case "expanded":
                    guard let flag = input as? Bool else { throw NativeServiceError("shell.expanded takes a boolean") }
                    self.setExpanded(flag)
                default: throw NativeServiceError("Unknown shell method: \(method)")
                }
                return NSNull()
            }, listen: { method, _, emit in
                self.nextListener += 1
                let id = self.nextListener
                switch method {
                case "presence":
                    self.presenceListeners[id] = emit
                    // The launch summon happens before the script subscribes.
                    if self.visible, let value = try? shellJSON(PresenceEvent(kind: .summon, mode: self.mode, retention: Self.retention)) {
                        emit(.value(value))
                    }
                    return { [weak self] in self?.presenceListeners[id] = nil }
                case "keys":
                    self.keyListeners[id] = emit
                    return { [weak self] in self?.keyListeners[id] = nil }
                default: throw NativeServiceError("Unknown shell stream: \(method)")
                }
            }, close: { [weak self] in
                self?.presenceListeners.removeAll()
                self?.keyListeners.removeAll()
            })
        }
    }
}

private func shellJSON<Value: Encodable>(_ value: Value) throws -> Any {
    try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: .fragmentsAllowed)
}

private func shellDecode<Value: Decodable>(_ type: Value.Type, from input: Any) throws -> Value {
    let data = try JSONSerialization.data(withJSONObject: input, options: .fragmentsAllowed)
    return try JSONDecoder().decode(type, from: data)
}
