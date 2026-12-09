import AppKit
import EffectSwiftUI
import SwiftUI

/// Every view the panel itself draws. Build once and keep the array: a new identity remounts the surface.
@MainActor
func panelViews() -> [NativeViewRegistration] {
    [
        NativeViewRegistration(name: "Panel") { (_: PanelProps, _: @escaping @MainActor (Silent) -> Void, children: [AnyView]) in
            PanelContainer(children: children)
        },
        NativeViewRegistration(name: "SearchBar") { (props: SearchBarProps, emit: @escaping @MainActor (String) -> Void, children: [AnyView]) in
            SearchBar(props: props, children: children) { emit("clear") }
        },
        NativeViewRegistration(name: "FilterBar") { (props: FilterBarProps, emit: @escaping @MainActor (String) -> Void) in
            FilterBar(props: props, pick: emit)
        },
        NativeViewRegistration(name: "ResultList") { (props: ResultListProps, emit: @escaping @MainActor (ResultListEvent) -> Void) in
            ResultList(props: props, emit: emit)
        },
        NativeViewRegistration(name: "EmptyState") { (props: EmptyStateProps, _: @escaping @MainActor (Silent) -> Void) in
            EmptyState(props: props)
        },
        NativeViewRegistration(name: "Footer") { (props: FooterProps, emit: @escaping @MainActor (Int) -> Void) in
            Footer(props: props, tap: emit)
        }
    ]
}

struct PanelProps: Decodable {
    let mode: PanelMode
    let expanded: Bool
}

struct SearchBarProps: Decodable {
    let mode: PanelMode
    let query: String
    let ghost: String?
    let keyChip: String?
}

struct FilterChip: Decodable {
    let id: String
    let label: String
    let count: Int
    let loading: Bool
}

struct FilterBarProps: Decodable {
    let title: String?
    let chips: [FilterChip]
    let selected: String?
}

struct EmptyStateProps: Decodable {
    let title: String
    let detail: String
}

struct FooterChip: Decodable {
    let label: String
    let key: String
    let enabled: Bool
}

struct FooterProps: Decodable {
    let summary: String
    let chips: [FooterChip]
}

private struct PanelContainer: View {
    let children: [AnyView]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(children.indices, id: \.self) { children[$0] }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

private struct SearchBar: View {
    /// The plain NSTextField draws its text after the field editor's line fragment padding.
    static let fieldTextInset: CGFloat = 2

    let props: SearchBarProps
    let children: [AnyView]
    let clear: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let tone = PanelTone(scheme)
        HStack(spacing: PanelMetrics.gap) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: PanelMetrics.searchIconSize))
                .foregroundStyle(tone.secondary)
            ZStack(alignment: .leading) {
                ForEach(children.indices, id: \.self) { children[$0] }
                if let ghost = props.ghost, !ghost.isEmpty {
                    Text(verbatim: ghost)
                        .font(.system(size: PanelType.input))
                        .foregroundStyle(tone.tertiary)
                        .lineLimit(1)
                        .offset(x: Self.queryWidth(props.query) + Self.fieldTextInset)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing(tone)
        }
        .padding(.horizontal, PanelMetrics.barPadding)
        .frame(height: PanelMetrics.searchHeight)
    }

    @ViewBuilder private func trailing(_ tone: PanelTone) -> some View {
        if !props.query.isEmpty {
            Button(action: clear) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: PanelMetrics.clearButtonSize))
                    .foregroundStyle(tone.tertiary)
                    .frame(width: PanelMetrics.clearHitSize, height: PanelMetrics.clearHitSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Clear")
        } else if let keyChip = props.keyChip, !keyChip.isEmpty {
            KeyChip(key: keyChip, color: tone.secondary)
        }
    }

    static func queryWidth(_ query: String) -> CGFloat {
        ceil((query as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: PanelType.input)]).width)
    }
}

private struct FilterBar: View {
    let props: FilterBarProps
    let pick: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let tone = PanelTone(scheme)
        HStack(spacing: PanelMetrics.snug) {
            if let title = props.title, !title.isEmpty {
                Text(verbatim: title)
                    .font(.system(size: PanelType.chip, weight: .medium))
                    .foregroundStyle(tone.secondary)
                    .padding(.horizontal, PanelMetrics.inset)
            } else {
                ForEach(props.chips, id: \.id) { chip in chipButton(chip, tone: tone) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, PanelMetrics.rowPadding)
        .frame(height: PanelMetrics.filterBarHeight)
    }

    private func chipButton(_ chip: FilterChip, tone: PanelTone) -> some View {
        let selected = chip.id == props.selected
        return Button { pick(chip.id) } label: {
            HStack(spacing: PanelMetrics.snug) {
                Text(verbatim: chip.label)
                    .font(.system(size: PanelType.chip, weight: .medium))
                    .foregroundStyle(selected ? Color.primary : tone.secondary)
                if chip.loading {
                    ProgressView().controlSize(.mini)
                } else {
                    Text(verbatim: String(chip.count))
                        .font(.system(size: PanelType.micro, weight: .medium).monospacedDigit())
                        .foregroundStyle(tone.secondary)
                }
            }
            .padding(.horizontal, PanelMetrics.inset)
            .frame(height: PanelMetrics.chipHeight)
            .background(Capsule().fill(selected ? Color.primary.opacity(PanelFill.chipSelected) : .clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct EmptyState: View {
    let props: EmptyStateProps
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: PanelMetrics.snug) {
            Text(verbatim: props.title).font(.system(size: PanelType.emptyState, weight: .medium))
            if !props.detail.isEmpty {
                Text(verbatim: props.detail)
                    .font(.system(size: PanelType.body))
                    .foregroundStyle(PanelTone(scheme).secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(PanelMetrics.barPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct Footer: View {
    let props: FooterProps
    let tap: (Int) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let tone = PanelTone(scheme)
        HStack(spacing: PanelMetrics.gap) {
            Text(verbatim: props.summary)
                .font(.system(size: PanelType.subtitle))
                .foregroundStyle(tone.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            ForEach(props.chips.indices, id: \.self) { index in
                let chip = props.chips[index]
                let color = chip.enabled ? tone.secondary : tone.tertiary
                Button { tap(index) } label: {
                    HStack(spacing: PanelMetrics.snug) {
                        Text(verbatim: chip.label).font(.system(size: PanelType.subtitle)).foregroundStyle(color)
                        KeyChip(key: chip.key, color: color)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!chip.enabled)
            }
        }
        .padding(.horizontal, PanelMetrics.edge)
        .frame(height: PanelMetrics.footerHeight)
        .background(Color.primary.opacity(PanelFill.footer))
        .overlay(alignment: .top) { Rectangle().fill(.primary.opacity(PanelFill.hairline)).frame(height: 1) }
    }
}
