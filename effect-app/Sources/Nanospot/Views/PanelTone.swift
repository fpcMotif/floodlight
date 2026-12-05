import AppKit
import SwiftUI

/// Text colors by role. `secondary` holds 4.5:1 on the panel; `tertiary` holds 3:1 and is for
/// placeholders, disabled text and quiet symbols.
struct PanelTone {
    let secondary: Color
    let tertiary: Color
    let blue: Color
    /// The selected row's wash over the panel.
    let selection: Double

    init(_ scheme: ColorScheme) {
        let dark = scheme == .dark
        secondary = Color(hex: dark ? 0xc2c2c7 : 0x55555a)
        tertiary = Color(hex: dark ? 0x67676c : 0x8d8d92)
        blue = Color(hex: dark ? 0x0a84ff : 0x0071e3)
        selection = dark ? 0.12 : 0.08
    }
}

enum PanelMetrics {
    static let searchHeight: CGFloat = 60
    static let filterBarHeight: CGFloat = 40
    static let footerHeight: CGFloat = 32
    static let rowHeight: CGFloat = 58
    static let rowPadding: CGFloat = 7
    static let rowRadius: CGFloat = 12
    static let maxVisibleRows = 7
    static let iconSize: CGFloat = 38
    static let topHitIconSize: CGFloat = 46
    static let iconTileRadius: CGFloat = rowRadius - 3
    static let tileSymbolScale: CGFloat = 0.58
    static let searchIconSize: CGFloat = 22
    static let clearButtonSize: CGFloat = 18
    static let clearHitSize: CGFloat = 24
    static let chipHeight: CGFloat = 26
    static let keyChipSize: CGFloat = 24
    static let keyChipRadius: CGFloat = 7
    static let rowKeyWidth: CGFloat = 30
    static let barPadding: CGFloat = 20
    static let edge: CGFloat = 14
    static let gap: CGFloat = 12
    static let inset: CGFloat = 10
    static let snug: CGFloat = 5
    static let text: CGFloat = 3
    static let listHeight = rowHeight * CGFloat(maxVisibleRows) + rowPadding * 2
}

enum PanelType {
    static let input: CGFloat = 24
    static let topHitTitle: CGFloat = 19
    static let rowTitle: CGFloat = 15
    static let emptyState: CGFloat = 13.5
    static let body: CGFloat = 12.5
    static let chip: CGFloat = 11.5
    static let subtitle: CGFloat = 11.5
    static let keyChip: CGFloat = 11
    static let micro: CGFloat = 10
}

enum PanelFill {
    static let footer = 0.04
    static let key = 0.1
    static let chipSelected = 0.14
    static let hairline = 0.1
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255,
                  blue: Double(hex & 0xff) / 255, opacity: 1)
    }
}

/// A small rounded key glyph such as "↩", "⌘2" or "esc".
struct KeyChip: View {
    let key: String
    let color: Color

    var body: some View {
        Text(verbatim: key)
            .font(.system(size: PanelType.keyChip, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, PanelMetrics.snug)
            .frame(minWidth: PanelMetrics.keyChipSize, minHeight: PanelMetrics.keyChipSize)
            .background(RoundedRectangle(cornerRadius: PanelMetrics.keyChipRadius, style: .continuous)
                .fill(.primary.opacity(PanelFill.key)))
    }
}

/// No events.
enum Silent: Encodable {
    func encode(to encoder: Encoder) throws {}
}
