import AppKit
import SwiftUI

struct ResultListProps: Decodable {
    let rows: [ResultRow]
    let selected: Int
    let topHit: Bool
    let shortcuts: Bool
}

/// Encodes as `{ "select": n }` or `{ "open": n }`.
struct ResultListEvent: Encodable, Equatable {
    let select: Int?
    let open: Int?

    static func select(_ index: Int) -> Self { Self(select: index, open: nil) }
    static func open(_ index: Int) -> Self { Self(select: nil, open: index) }
}

@MainActor
enum RowIcons {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    static func icon(forFile path: String) -> NSImage {
        if let cached = cache.object(forKey: path as NSString) { return cached }
        let icon = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(icon, forKey: path as NSString)
        return icon
    }
}

/// The key chip a row shows: "↩" on the selection, "⌘2"…"⌘6" on rows 2–6 when shortcuts are on.
func resultRowKey(index: Int, selected: Int, shortcuts: Bool) -> String? {
    if index == selected { return "↩" }
    if shortcuts, (1...5).contains(index) { return "⌘\(index + 1)" }
    return nil
}

struct ResultList: View {
    let props: ResultListProps
    let emit: (ResultListEvent) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(props.rows.indices, id: \.self) { index in
                        ResultRowView(row: props.rows[index], index: index, props: props)
                            .id(index)
                            .onTapGesture(count: 2) { emit(.open(index)) }
                            .simultaneousGesture(TapGesture().onEnded { emit(.select(index)) })
                    }
                }
                .padding(PanelMetrics.rowPadding)
            }
            .scrollIndicators(.never)
            .frame(maxWidth: .infinity, maxHeight: PanelMetrics.listHeight)
            .onChange(of: props.selected) { _, selected in
                guard props.rows.indices.contains(selected) else { return }
                proxy.scrollTo(selected)
            }
        }
    }
}

private struct ResultRowView: View {
    let row: ResultRow
    let index: Int
    let props: ResultListProps
    @Environment(\.colorScheme) private var scheme

    private var isTopHit: Bool { props.topHit && index == 0 }

    var body: some View {
        let tone = PanelTone(scheme)
        let selected = index == props.selected
        HStack(spacing: PanelMetrics.gap) {
            icon(tone)
            VStack(alignment: .leading, spacing: PanelMetrics.text) {
                Text(title)
                    .font(.system(size: isTopHit ? PanelType.topHitTitle : PanelType.rowTitle,
                                  weight: isTopHit ? .semibold : .medium))
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(verbatim: subtitle)
                        .font(.system(size: PanelType.subtitle))
                        .foregroundStyle(tone.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: PanelMetrics.snug)
            if let key = resultRowKey(index: index, selected: props.selected, shortcuts: props.shortcuts) {
                KeyChip(key: key, color: tone.secondary).frame(minWidth: PanelMetrics.rowKeyWidth)
            }
        }
        .padding(.horizontal, PanelMetrics.inset)
        .frame(height: PanelMetrics.rowHeight)
        .background(RoundedRectangle(cornerRadius: PanelMetrics.rowRadius, style: .continuous)
            .fill(selected ? Color.primary.opacity(tone.selection) : .clear))
        .contentShape(Rectangle())
    }

    private var subtitle: String {
        [row.subtitle, row.detail].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var title: AttributedString {
        let title = row.title as NSString
        guard let from = row.boldFrom, from > 0, from < title.length else { return AttributedString(row.title) }
        let head = AttributedString(title.substring(to: from))
        var tail = AttributedString(title.substring(from: from))
        tail.inlinePresentationIntent = .stronglyEmphasized
        return head + tail
    }

    @ViewBuilder private func icon(_ tone: PanelTone) -> some View {
        let size = isTopHit ? PanelMetrics.topHitIconSize : PanelMetrics.iconSize
        if row.kind != .web, let path = row.path {
            Image(nsImage: RowIcons.icon(forFile: path))
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        } else {
            RoundedRectangle(cornerRadius: PanelMetrics.iconTileRadius, style: .continuous)
                .fill(tone.blue)
                .frame(width: size, height: size)
                .overlay {
                    Image(systemName: row.symbol ?? "globe")
                        .font(.system(size: size * PanelMetrics.tileSymbolScale, weight: .medium))
                        .foregroundStyle(.white)
                }
        }
    }
}
