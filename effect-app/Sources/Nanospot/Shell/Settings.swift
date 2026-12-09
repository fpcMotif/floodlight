import AppKit
import ServiceManagement
import SwiftUI

enum Settings {
    static let openAtLoginKey = "open_at_login"
    static let webSuggestionsKey = "web_suggestions"

    static var webSuggestionsEnabled: Bool {
        get { UserDefaults.standard.object(forKey: webSuggestionsKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: webSuggestionsKey) }
    }

    /// `SMAppService.mainApp` only works for a binary inside an app bundle.
    static var loginItemAvailable: Bool { Bundle.main.bundlePath.hasSuffix(".app") }

    static func registersAtLaunch(storedChoice: Bool?, status: SMAppService.Status, bundlePath: String) -> Bool {
        bundlePath.hasPrefix("/Applications/") && bundlePath.hasSuffix(".app") && storedChoice == nil && status == .notRegistered
    }

    static func registerAtFirstLaunch() {
        guard loginItemAvailable else { return }
        let stored = UserDefaults.standard.object(forKey: openAtLoginKey) as? Bool
        guard registersAtLaunch(storedChoice: stored, status: SMAppService.mainApp.status, bundlePath: Bundle.main.bundlePath) else {
            return
        }
        setOpenAtLogin(true)
    }

    @discardableResult
    static func setOpenAtLogin(_ on: Bool) -> SMAppService.Status {
        UserDefaults.standard.set(on, forKey: openAtLoginKey)
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Nanospot: open at login %@ failed: %@", on ? "register" : "unregister", error.localizedDescription)
        }
        return SMAppService.mainApp.status
    }
}

/// The settings window: 360 pt wide, closed by Escape or ⌘W.
@MainActor
final class SettingsWindow {
    private var window: SettingsNSWindow?

    func open() {
        let window = self.window ?? makeWindow()
        self.window = window
        if !window.isVisible, let screen = NSScreen.underPointer {
            let visible = screen.visibleFrame
            let size = window.frame.size
            window.setFrameOrigin(NSPoint(x: (visible.midX - size.width / 2).rounded(), y: (visible.midY - size.height / 2).rounded()))
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> SettingsNSWindow {
        let window = SettingsNSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 100),
                                      styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = "Nanospot Settings"
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: SettingsView())
        host.sizingOptions = [.preferredContentSize]
        window.contentView = host
        return window
    }
}

private final class SettingsNSWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { close() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers == "w" {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct SettingsView: View {
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var webSuggestions = Settings.webSuggestionsEnabled

    var body: some View {
        VStack(spacing: 0) {
            if Settings.loginItemAvailable {
                row("Open at login") {
                    if loginStatus == .requiresApproval {
                        Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                            .controlSize(.small)
                    }
                    Toggle("Open at login", isOn: Binding(
                        get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                        set: { loginStatus = Settings.setOpenAtLogin($0) }
                    ))
                    .toggleStyle(.switch).labelsHidden()
                }
                Divider()
            }
            row("Web suggestions") {
                Toggle("Web suggestions", isOn: Binding(
                    get: { webSuggestions },
                    set: { webSuggestions = $0; Settings.webSuggestionsEnabled = $0 }
                ))
                .toggleStyle(.switch).labelsHidden()
            }
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(.primary.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.1), lineWidth: 1))
        .padding(20)
        .frame(width: 360)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = SMAppService.mainApp.status
        }
    }

    private func row<Trailing: View>(_ title: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.system(size: 13, weight: .medium))
            Spacer()
            trailing()
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
    }
}
