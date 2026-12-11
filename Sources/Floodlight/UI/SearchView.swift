import FloodlightEngine
import SwiftUI

struct SearchView: View {
    let model: SearchCoordinator
    let usesGlassSlab: Bool
    let boardContext: ClipboardBoardContext
    @Environment(\.colorScheme) private var colorScheme

    init(
        model: SearchCoordinator,
        usesGlassSlab: Bool = false,
        boardContext: ClipboardBoardContext = ClipboardBoardContext()
    ) {
        self.model = model
        self.usesGlassSlab = usesGlassSlab
        self.boardContext = boardContext
    }

    var body: some View {
        VStack(spacing: 0) {
            SearchBar(model: model)
            SearchResultsSection(model: model, boardContext: boardContext)
        }
        .frame(
            width: FloodlightMetrics.resolvedPanelWidth(isClipboardMode: model.isClipboardMode),
            alignment: .top
        )
        .modifier(FloodlightSurface())
        .clipShape(
            RoundedRectangle(
                cornerRadius: FloodlightMetrics.cornerRadius,
                style: .continuous
            )
        )
        .overlay {
            if !usesGlassSlab {
                RoundedRectangle(
                    cornerRadius: FloodlightMetrics.cornerRadius,
                    style: .continuous
                )
                .strokeBorder(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [
                                .white.opacity(FloodlightMetrics.slabDarkTopStrokeOpacity),
                                .white.opacity(FloodlightMetrics.slabMidStrokeOpacity),
                                .white.opacity(FloodlightMetrics.slabBottomStrokeOpacity),
                            ]
                            : [
                                .white.opacity(FloodlightMetrics.slabLightTopStrokeOpacity),
                                .black.opacity(FloodlightMetrics.slabMidStrokeOpacity),
                                .black.opacity(FloodlightMetrics.slabBottomStrokeOpacity),
                            ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: FloodlightMetrics.slabStrokeWidth
                )
            }
        }
    }
}

private struct SearchBar: View {
    @Bindable var model: SearchCoordinator
    @State private var isClearButtonHovered = false

    var body: some View {
        HStack(alignment: .center, spacing: FloodlightMetrics.searchBarSpacing) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: FloodlightMetrics.searchIconSize, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary)
                .frame(
                    width: FloodlightMetrics.searchIconSize,
                    height: FloodlightMetrics.searchIconSize
                )
                .transaction { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }

            if let engine = model.activeWebEngine {
                WebModeToken(engine: engine)
                    .transaction { transaction in
                        transaction.animation = nil
                        transaction.disablesAnimations = true
                    }
            } else if model.isClipboardMode {
                ClipboardModeToken()
                    .transaction { transaction in
                        transaction.animation = nil
                        transaction.disablesAnimations = true
                    }
            }

            FloodlightTextField(
                text: $model.query,
                placeholder: model.isClipboardMode ? "Filter clipboard" : "Floodlight",
                focusGeneration: model.focusGeneration,
                onSubmit: model.openSelection,
                onCommandSubmit: model.revealSelection,
                onOptionSubmit: model.copySelection,
                // Esc is layered by the coordinator: exit web mode first,
                // dismiss the panel second.
                onCancel: model.handleEscape,
                onTab: model.handleTab,
                onShiftTab: model.handleShiftTab,
                onBackspaceOnEmpty: model.handleBackspaceOnEmptyQuery
            )

            trailingAccessory
                .transaction { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
        }
        .padding(.horizontal, FloodlightMetrics.searchBarHorizontalPadding)
        .frame(height: FloodlightMetrics.searchHeight, alignment: .center)
        // No background in any mode (#94): the row's surface is the shared
        // glass slab, so the bar is the same capsule whichever mode the
        // panel is in. A legibility treatment here would have to apply to
        // every mode, not one.
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }

    /// A clear button once there's a query to clear, or — while idle, if
    /// the registered shortcut is known — a trailing hint chip naming it.
    /// The two are mutually exclusive by construction (the chip only shows
    /// when the field is empty), so this is one slot, not an overlay.
    @ViewBuilder
    private var trailingAccessory: some View {
        if !model.query.isEmpty {
            Button {
                model.query = ""
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: FloodlightMetrics.clearButtonSize))
                    .foregroundStyle(isClearButtonHovered ? .primary : .secondary)
                    .frame(
                        width: FloodlightMetrics.clearButtonSize,
                        height: FloodlightMetrics.clearButtonSize
                    )
                    .frame(
                        width: FloodlightMetrics.clearButtonHitSize,
                        height: FloodlightMetrics.clearButtonHitSize
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isClearButtonHovered = $0 }
            .accessibilityLabel("Clear search")
        } else if model.isClipboardMode {
            if let shortcut = model.activeClipboardShortcutDisplayName {
                KeyChip(label: shortcut)
                    .accessibilityLabel("Clipboard shortcut \(shortcut)")
            }
        } else if let shortcut = model.activeShortcutDisplayName {
            KeyChip(label: shortcut)
                .accessibilityLabel("Summon shortcut \(shortcut)")
        }
    }
}

/// The web-mode token on the field's leading edge: the active engine's
/// title beside the web kind's globe, in the same chip language as the
/// filter bar. Purely indicative — exiting the mode is Esc/Shift-Tab/
/// backspace-on-empty, so the token needs no interaction of its own.
private struct WebModeToken: View {
    let engine: KeywordEngine

    var body: some View {
        Image(systemName: engine.symbolName)
            .font(FloodlightMetrics.Typography.modeToken)
            .foregroundStyle(engine.tint.color)
            .frame(width: FloodlightMetrics.modeTokenSize, height: FloodlightMetrics.modeTokenSize)
            .modifier(FloodlightChipSurface(isSelected: true))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(engine.name)
    }
}

/// Branches on Clipboard mode exactly once: the board is a different body
/// with a different owner of its facts (Clipboard Search, ADR 0008), so the
/// local and web paths below never ask which mode they are in.
private struct SearchResultsSection: View {
    let model: SearchCoordinator
    let boardContext: ClipboardBoardContext

    var body: some View {
        if model.isClipboardMode {
            // No divider here: the well's own top edge — where its opaque
            // fill starts — is the separation from the glass search row
            // above it (#57 "glass field, solid well").
            ClipboardWell(
                model: model,
                clipboardSearch: model.clipboardSearch,
                boardContext: boardContext
            )
        } else if !model.query.isEmpty {
            Divider().opacity(FloodlightMetrics.clipboardDividerOpacity)
            // Web mode publishes no filter options — rendering the bar
            // anyway leaves an empty strip between the field and the
            // rows. Its height goes to the results, so the panel never
            // resizes.
            if showsFilterBar {
                SearchFilterBar(model: model)
            }
            resultsContent
                .frame(height: resultsHeight)
        }
    }

    private var showsFilterBar: Bool {
        !model.filterOptions.isEmpty
    }

    private var resultsHeight: CGFloat {
        FloodlightMetrics.panelHeight(hasQuery: true, isClipboardMode: false)
            - FloodlightMetrics.searchHeight
            - 1
            - (showsFilterBar ? FloodlightMetrics.filterBarHeight : 0)
    }

    @ViewBuilder
    private var resultsContent: some View {
        if model.results.isEmpty {
            EmptyResultsView(filter: model.selectedFilter, query: model.query)
        } else {
            ResultList(model: model)
        }
    }
}

/// Shown only when the active filter yields zero rows — the unfiltered
/// list is never empty, since the web fallback always fills the last slot.
/// Selection and key handling need no special-casing: an empty `results`
/// array already behaves as an ordinary zero-row list everywhere else.
struct EmptyResultsView: View {
    let filter: SearchResultFilter
    let query: String
    let isClipboardMode: Bool

    init(filter: SearchResultFilter, query: String, isClipboardMode: Bool = false) {
        self.filter = filter
        self.query = query
        self.isClipboardMode = isClipboardMode
    }

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            Text(emptyMessage)
                .font(FloodlightMetrics.Typography.emptyState)
                .foregroundStyle(FloodlightMetrics.placeholderStyle)
                .multilineTextAlignment(.center)
                .padding(.horizontal, FloodlightMetrics.emptyStateHorizontalPadding)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }

    private var emptyMessage: String {
        if isClipboardMode {
            if query.isEmpty, filter == .all {
                return "Clipboard history is empty. Copied text, files, and images will appear here."
            }
            if query.isEmpty {
                return "No \(filter.title.lowercased()) clipboard entries"
            }
            return "No matching clipboard \(filter.title.lowercased()) for “\(query)”"
        }
        return ResultShowcase.emptyStateMessage(filter: filter, query: query)
    }
}

struct SearchFilterBar: View {
    let model: SearchCoordinator

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            chips
                .padding(.horizontal, FloodlightMetrics.filterBarHorizontalPadding)
        }
        .scrollClipDisabled()
        .frame(height: FloodlightMetrics.filterBarHeight)
        .accessibilityLabel("Search filters")
    }

    private var chips: some View {
        chipRow
    }

    private var chipRow: some View {
        HStack(spacing: FloodlightMetrics.filterChipRowSpacing) {
            ForEach(model.filterOptions) { option in
                SearchFilterChip(
                    option: option,
                    isSelected: model.selectedFilter == option.filter
                ) {
                    model.selectFilter(option.filter)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .center)
    }
}

private struct SearchFilterChip: View {
    let option: SearchFilterOption
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: FloodlightMetrics.filterChipInnerSpacing) {
                Image(systemName: option.filter.symbolName)
                    .font(FloodlightMetrics.Typography.filterChipIcon)
                    .foregroundStyle(isSelected ? .primary : .secondary)

                Text(option.filter.title)
                Group {
                    if option.isLoading {
                        ProgressView()
                            .controlSize(.mini)
                            .progressViewStyle(.circular)
                    } else {
                        Text(option.count.formatted(.number.notation(.compactName)))
                            .monospacedDigit()
                    }
                }
                .font(FloodlightMetrics.Typography.filterChipCount)
                .foregroundStyle(.secondary)
                .frame(
                    width: FloodlightMetrics.filterChipCountWidth,
                    height: FloodlightMetrics.filterChipCountHeight
                )
            }
            .font(FloodlightMetrics.Typography.chip)
            .foregroundStyle(.primary)
            .padding(.leading, FloodlightMetrics.filterChipLeadingPadding)
            .padding(.trailing, FloodlightMetrics.filterChipTrailingPadding)
            .frame(height: FloodlightMetrics.filterChipHeight)
            .modifier(FloodlightChipSurface(isSelected: isSelected))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityLabel(option.filter.title)
        .accessibilityValue(
            option.isLoading ? "Loading" : "\(option.count) results"
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct ResultList: View {
    let model: SearchCoordinator

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                resultStack
                    .padding(FloodlightMetrics.resultPadding)
            }
            .modifier(FloodlightScrollEdge())
            .onChange(of: model.selectedID) {
                guard let selectedID = model.selectedID else { return }
                guard let index = model.results.firstIndex(where: { $0.id == selectedID }) else {
                    return
                }
                guard
                    index == 0
                    || index >= FloodlightMetrics.maximumVisibleResults
                else {
                    return
                }
                proxy.scrollTo(selectedID)
            }
        }
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }

    private var resultStack: some View {
        // Keep one container identity as progressive snapshots add rows.
        // Swapping VStack for LazyVStack at a count threshold reconstructs
        // every row and briefly replaces loaded icons with placeholders.
        LazyVStack(spacing: 0) {
            resultRows
        }
    }

    /// One flat, ranked list — no grouping. The Top Hit row gets its own
    /// visual treatment from `ResultRow` itself (a taller icon, a heavier
    /// title, a quiet wash), never a section header: #28 explicitly rejects
    /// grouped/sectioned results, so nothing here inserts a divider between
    /// the Top Hit row and the rest.
    @ViewBuilder
    private var resultRows: some View {
        if #available(macOS 26.0, *) {
            ForEach(model.results.enumerated(), id: \.element.id) { index, item in
                row(for: item, index: index)
            }
        } else {
            ForEach(Array(model.results.enumerated()), id: \.element.id) { index, item in
                row(for: item, index: index)
            }
        }
    }

    private func row(for item: SearchItem, index: Int) -> some View {
        Button {
            model.select(item)
        } label: {
            ResultRow(
                item: item,
                isSelected: model.selectedID == item.id,
                isTopHit: !model.isClipboardMode && ResultShowcase.isTopHit(
                    index: index,
                    resultCount: model.results.count,
                    filter: model.selectedFilter
                ),
                assistantState: model.assistantAnswerState(for: item),
                tabCompletionHint: model.tabCompletionHint(for: item),
                isCompact: model.isClipboardMode
            )
            .equatable()
        }
        .buttonStyle(.plain)
        .focusable(false)
        .simultaneousGesture(
            TapGesture(count: 2)
                .onEnded {
                    model.activate(item)
                }
        )
        .id(item.id)
        .contextMenu {
            Button("Open") {
                model.activate(item)
            }
            if item.fileURL != nil {
                Button("Show in Finder") {
                    model.revealSelection()
                }
            }
            Divider()
            Button(role: .destructive) {
                model.excludeFromSearch(item)
            } label: {
                Label("Exclude '\(item.title)' from Search", systemImage: "nosign")
            }
        }
        .onDrag {
            guard let url = item.fileURL else {
                return NSItemProvider(object: item.title as NSString)
            }
            return NSItemProvider(contentsOf: url)
                ?? NSItemProvider(object: url.path as NSString)
        }
        .accessibilityLabel(item.title)
        .accessibilityHint("Select \(item.kind.label). Double-click or press Return to open.")
        .accessibilityAddTraits(model.selectedID == item.id ? .isSelected : [])
        .accessibilityAction(.default) {
            model.activate(item)
        }
    }
}
