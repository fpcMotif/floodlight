import AppKit
import SwiftUI

enum FullDiskAccess {
    /// Readable only with Full Disk Access.
    static let probePath = "/Library/Application Support/com.apple.TCC/TCC.db"
    static let settingsURLs = [
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles",
        "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    ]

    static var granted: Bool {
        let descriptor = open(probePath, O_RDONLY)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    static func openSettings() {
        for string in settingsURLs {
            if let url = URL(string: string), NSWorkspace.shared.open(url) { return }
        }
    }

    /// 500 ms for the first minute, then every 5 s.
    static func pollInterval(afterPolls polls: Int) -> TimeInterval {
        precondition(polls >= 0)
        return polls < 120 ? 0.5 : 5
    }
}

/// Floats a card beside System Settings until Full Disk Access is granted, then calls `onGranted` once.
@MainActor
final class FullDiskAccessGuide {
    private let onGranted: () -> Void
    private let model = GuideModel()
    private var card: NSPanel?
    private var timer: Timer?
    private var polls = 0

    init(onGranted: @escaping () -> Void) { self.onGranted = onGranted }

    func start() {
        precondition(timer == nil)
        FullDiskAccess.openSettings()
        showCard()
        schedulePoll()
    }

    private func schedulePoll() {
        let interval = FullDiskAccess.pollInterval(afterPolls: polls)
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    private func poll() {
        polls += 1
        guard FullDiskAccess.granted else { return schedulePoll() }
        timer = nil
        model.granted = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.card?.orderOut(nil)
            self.card = nil
            self.onGranted()
        }
    }

    private func showCard() {
        let card = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 110),
                           styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                           backing: .buffered, defer: true)
        card.level = .floating
        card.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        card.backgroundColor = .clear
        card.isOpaque = false
        card.hasShadow = true
        card.isReleasedWhenClosed = false
        card.isMovableByWindowBackground = true
        let host = NSHostingView(rootView: GuideCard(model: model) { [weak self] in
            self?.card?.orderOut(nil)
            self?.card = nil
        })
        host.sizingOptions = []
        card.contentView = host
        if let visible = NSScreen.underPointer?.visibleFrame {
            card.setFrameOrigin(NSPoint(x: visible.maxX - 380 - 24, y: visible.maxY - 110 - 24))
        }
        card.orderFrontRegardless()
        self.card = card
    }
}

@MainActor @Observable
private final class GuideModel {
    var granted = false
}

private struct GuideCard: View {
    let model: GuideModel
    let close: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 56, height: 56)
                .onDrag { NSItemProvider(object: Bundle.main.bundleURL as NSURL) }
            VStack(alignment: .leading, spacing: 4) {
                if model.granted {
                    Text("Full Disk Access Granted").font(.system(size: 13, weight: .semibold))
                    Text("You're ready to search everywhere.").font(.system(size: 12)).foregroundStyle(.secondary)
                } else {
                    Text("Drag Nanospot into the Full Disk Access list").font(.system(size: 13, weight: .semibold))
                    Text("Or click + in System Settings and choose Nanospot").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .frame(width: 380, height: 110)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(alignment: .topTrailing) {
            Button(action: close) { Image(systemName: "xmark.circle.fill").font(.system(size: 14)) }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .padding(8)
        }
    }
}
