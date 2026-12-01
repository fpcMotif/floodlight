import SwiftUI

@MainActor
struct FieldView: View {
    let node: NativeNode

    var body: some View {
        #if os(macOS)
        NativeField(
            node: node, text: node.text, placeholder: node.placeholder, label: node.controlLabel,
            fontSize: node.fontSize, plain: node.plain, focusRevision: node.focusRevision
        )
        #else
        let field = TextField(
            text: Binding(get: { node.text }, set: { node.change(text: $0) }),
            prompt: Text(verbatim: node.placeholder)
        ) { Text(verbatim: node.controlLabel) }
            .font(node.fontSize > 0 ? .system(size: node.fontSize) : nil)
            .onSubmit { _ = node.fieldEvent("submit") }
            .modifier(NodeFocus(node: node))
        if node.plain { field.textFieldStyle(.plain) } else { field.textFieldStyle(.roundedBorder) }
        #endif
    }
}

#if os(macOS)
import AppKit

/// An `NSTextField` keeps the system field editor, so marked text from an input method
/// stays native until it is committed. Script never sees or overwrites a composition.
@MainActor
private struct NativeField: NSViewRepresentable {
    let node: NativeNode
    let text: String
    let placeholder: String
    let label: String
    let fontSize: Double
    let plain: Bool
    let focusRevision: UInt

    func makeCoordinator() -> Coordinator { Coordinator(node: node) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.delegate = context.coordinator
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.node = node
        if field.placeholderString != placeholder { field.placeholderString = placeholder }
        field.setAccessibilityLabel(label.isEmpty ? nil : label)
        let font = NSFont.systemFont(ofSize: fontSize > 0 ? fontSize : NSFont.systemFontSize)
        if field.font != font { field.font = font }
        if field.isBezeled == plain {
            field.isBezeled = !plain
            field.isBordered = !plain
            field.drawsBackground = !plain
            field.focusRingType = plain ? .none : .default
        }
        coordinator.show(text, in: field)
        guard coordinator.appliedFocus != focusRevision else { return }
        coordinator.appliedFocus = focusRevision
        node.applyFocusRequest { focused in
            // The field may not be in its window until this update has been committed.
            DispatchQueue.main.async {
                guard let window = field.window else { return }
                if focused, field.currentEditor() == nil { window.makeFirstResponder(field) }
                else if !focused, field.currentEditor() != nil { window.makeFirstResponder(nil) }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var node: NativeNode
        var appliedFocus: UInt = 0

        init(node: NativeNode) { self.node = node }

        func show(_ text: String, in field: NSTextField) {
            guard let editor = field.currentEditor() as? NSTextView else {
                if field.stringValue != text { field.stringValue = text }
                return
            }
            guard !editor.hasMarkedText(), editor.string != text else { return }
            let selection = editor.selectedRange()
            let length = (text as NSString).length
            editor.string = text
            let location = min(selection.location, length)
            editor.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            if let editor = field.currentEditor() as? NSTextView, editor.hasMarkedText() { return }
            node.change(text: field.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.insertNewline(_:)): return node.fieldEvent("submit")
            case #selector(NSResponder.moveUp(_:)): return node.fieldEvent("key", "up")
            case #selector(NSResponder.moveDown(_:)): return node.fieldEvent("key", "down")
            case #selector(NSResponder.cancelOperation(_:)): return node.fieldEvent("key", "escape")
            case #selector(NSResponder.insertTab(_:)): return node.fieldEvent("key", "tab")
            case #selector(NSResponder.insertBacktab(_:)): return node.fieldEvent("key", "backtab")
            default: return false
            }
        }
    }
}
#endif
