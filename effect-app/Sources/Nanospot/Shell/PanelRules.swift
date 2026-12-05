import CoreGraphics

/// What a hotkey press does to the panel, given what the panel shows now.
enum PanelToggle: Equatable {
    case hide
    /// Order the hidden panel in, showing `mode`.
    case show(PanelMode)
    /// The panel is already on screen: switch it to `mode` in place and bring it to the front.
    case front(PanelMode)

    static func outcome(visible: Bool, key: Bool, showing: PanelMode, hotkey: PanelMode) -> PanelToggle {
        guard visible else { return .show(hotkey) }
        if key, showing == hotkey { return .hide }
        return .front(hotkey)
    }
}

/// Panel frames in screen coordinates (origin bottom-left).
enum PanelPlacement {
    static let width: CGFloat = 760
    static let collapsedHeight: CGFloat = 60
    static let expandedHeight: CGFloat = 560
    static let cornerRadius: CGFloat = collapsedHeight / 2
    /// The search field's centre sits at this share of the visible frame's height, from the bottom.
    static let fieldCentre: CGFloat = 0.68

    static func height(expanded: Bool) -> CGFloat { expanded ? expandedHeight : collapsedHeight }

    static func frame(visible: CGRect, height: CGFloat) -> CGRect {
        precondition(height > 0 && visible.width > 0 && visible.height > 0)
        let top = visible.minY + visible.height * fieldCentre + collapsedHeight / 2
        let frame = CGRect(x: visible.midX - width / 2, y: top - height, width: width, height: height)
        return clamped(frame, to: visible)
    }

    /// Keeps the top edge and the horizontal centre of `frame`.
    static func resized(_ frame: CGRect, height: CGFloat, visible: CGRect) -> CGRect {
        precondition(height > 0)
        let resized = CGRect(x: frame.midX - frame.width / 2, y: frame.maxY - height, width: frame.width, height: height)
        return clamped(resized, to: visible)
    }

    static func clamped(_ frame: CGRect, to visible: CGRect) -> CGRect {
        let x = min(max(frame.minX, visible.minX), max(visible.minX, visible.maxX - frame.width))
        let y = min(max(frame.minY, visible.minY), max(visible.minY, visible.maxY - frame.height))
        let placed = CGRect(x: x.rounded(), y: y.rounded(), width: frame.width, height: frame.height)
        assert(placed.width == frame.width && placed.height == frame.height)
        return placed
    }
}

/// Decides which key presses the panel's key monitor swallows and forwards to the script.
enum KeyRouting {
    struct Modifiers: OptionSet, Sendable {
        let rawValue: UInt8
        static let command = Modifiers(rawValue: 1 << 0)
        static let option = Modifiers(rawValue: 1 << 1)
        static let shift = Modifiers(rawValue: 1 << 2)
        static let control = Modifiers(rawValue: 1 << 3)
    }

    enum Code {
        static let returnKey: UInt16 = 36
        static let keypadEnter: UInt16 = 76
        static let tab: UInt16 = 48
        static let space: UInt16 = 49
        static let delete: UInt16 = 51
        static let escape: UInt16 = 53
        static let right: UInt16 = 124
        static let down: UInt16 = 125
        static let up: UInt16 = 126
    }

    static let digits: [UInt16: String] = [
        29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9"
    ]
    static let commandKeys: [UInt16: String] = [
        8: "c", 15: "r", 31: "o", 40: "k", 2: "d", 16: "y", 47: ".", 43: ","
    ]

    static func event(keyCode: UInt16, modifiers: Modifiers, field: FieldState) -> KeyEvent? {
        guard !modifiers.contains(.control) else { return nil }
        let command = modifiers.contains(.command)
        let option = modifiers.contains(.option)
        let shift = modifiers.contains(.shift)
        func forward(_ key: String) -> KeyEvent { KeyEvent(key: key, command: command, option: option, shift: shift) }

        switch keyCode {
        case Code.up: return forward("up")
        case Code.down: return forward("down")
        case Code.escape: return forward("escape")
        case Code.tab: return forward("tab")
        case Code.returnKey, Code.keypadEnter: return forward("return")
        case Code.right:
            return field.completing && !command && !shift ? forward("right") : nil
        case Code.delete:
            if command, shift != option { return forward("delete") }
            return field.mode == .board && field.empty && modifiers.isEmpty ? forward("delete") : nil
        case Code.space:
            return field.mode == .board && field.empty && modifiers.isEmpty ? forward("space") : nil
        default:
            guard modifiers == .command else { return nil }
            if let digit = digits[keyCode] { return forward(digit) }
            if let letter = commandKeys[keyCode] { return forward(letter) }
            return nil
        }
    }
}
