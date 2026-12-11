import AppKit
import SwiftUI

struct ClipboardModeToken: View {
    var body: some View {
        Image(systemName: "doc.on.clipboard")
            .font(FloodlightMetrics.Typography.modeToken)
            .foregroundStyle(Color.accentColor)
            .frame(
                width: FloodlightMetrics.modeTokenSize,
                height: FloodlightMetrics.modeTokenSize
            )
            .modifier(FloodlightChipSurface(isSelected: true))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Clipboard")
    }
}

/// The board body (#57 review): filter bar, list/inspector, footer
/// divider, and footer sit on one opaque "well" — a solid fill with a
/// hairline inside stroke, inset from the panel's glass on its leading,
/// trailing, and bottom edges only, so its top edge reads as the seam
/// between the glass field above and the solid board below.
///
/// The list and the filter bar are the session's rows and intents, so they
/// keep the coordinator; the inspector and the footer's affordances read
/// what Clipboard Search publishes about the selection.
struct ClipboardWell: View {
    let model: SearchCoordinator
    let clipboardSearch: ClipboardSearch
    let boardContext: ClipboardBoardContext

    var body: some View {
        VStack(spacing: 0) {
            if showsFilterBar {
                SearchFilterBar(model: model)
            }
            content
                .frame(height: contentHeight)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(wellShape)
        .overlay(
            wellShape.strokeBorder(
                Color.primary.opacity(FloodlightMetrics.clipboardWellStrokeOpacity),
                lineWidth: 1
            )
        )
        .padding(.leading, FloodlightMetrics.clipboardWellInset)
        .padding(.trailing, FloodlightMetrics.clipboardWellInset)
        .padding(.bottom, FloodlightMetrics.clipboardWellInset)
    }

    private var showsFilterBar: Bool {
        !model.filterOptions.isEmpty
    }

    /// The board has no divider under the search row to subtract — it
    /// subtracts the well's own bottom inset instead, since that space also
    /// sits outside the content this height is sized for.
    private var contentHeight: CGFloat {
        FloodlightMetrics.panelHeight(hasQuery: true, isClipboardMode: true)
            - FloodlightMetrics.searchHeight
            - FloodlightMetrics.clipboardWellInset
            - (showsFilterBar ? FloodlightMetrics.filterBarHeight : 0)
    }

    private var wellShape: RoundedRectangle {
        RoundedRectangle(
            cornerRadius: FloodlightMetrics.clipboardWellCornerRadius,
            style: .continuous
        )
    }

    @ViewBuilder
    private var content: some View {
        if model.results.isEmpty {
            EmptyResultsView(
                filter: model.selectedFilter,
                query: model.query,
                isClipboardMode: true
            )
        } else {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    ResultList(model: model)
                        .frame(width: FloodlightMetrics.clipboardListWidth)
                    Divider().opacity(FloodlightMetrics.clipboardDividerOpacity)
                    ClipboardInspectorPane(
                        snapshot: clipboardSearch.inspector,
                        imagePayloadProvider: { [clipboardSearch] entryID in
                            clipboardSearch.fullImageData(for: entryID)
                        }
                    )
                    .frame(maxWidth: .infinity)
                    .background(
                        Color.primary.opacity(FloodlightMetrics.clipboardInspectorWashOpacity)
                    )
                }
                Divider().opacity(FloodlightMetrics.clipboardDividerOpacity)
                ClipboardFooterBar(
                    entryCount: model.results.count,
                    commands: ClipboardBoardCommands(session: model),
                    clipboardSearch: clipboardSearch,
                    boardContext: boardContext
                )
            }
        }
    }
}

/// The board's footer holds no coordinator: the count and the three
/// Selected-Result commands arrive from the well, and everything that
/// enables a chip is what Clipboard Search publishes.
private struct ClipboardFooterBar: View {
    let entryCount: Int
    let commands: ClipboardBoardCommands
    let clipboardSearch: ClipboardSearch
    let boardContext: ClipboardBoardContext

    /// Names the application that was frontmost when the panel opened (#57),
    /// and says "Copy" once Return cannot paste there (#66).
    private var pasteLabel: String {
        ClipboardBoardContext.pasteLabel(
            targetAppName: boardContext.pasteTargetAppName,
            isDeliveryAvailable: boardContext.isPasteDeliveryAvailable
        )
    }

    var body: some View {
        HStack(spacing: FloodlightMetrics.clipboardFooterSpacing) {
            Text("\(entryCount) \(entryCount == 1 ? "entry" : "entries")")
                .font(FloodlightMetrics.Typography.footerCount)
                .foregroundStyle(.secondary)

            Spacer()

            HStack(spacing: FloodlightMetrics.clipboardFooterChipSpacing) {
                Button(action: commands.paste) {
                    FooterChip(title: pasteLabel, key: "↵")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(pasteLabel)

                // Always laid out: arrowing from a previewable entry to a
                // plain one must not slide the other chips sideways.
                Button {
                    boardContext.requestPreview()
                } label: {
                    FooterChip(title: "Preview", key: "␣")
                }
                .buttonStyle(.plain)
                .disabled(!canPreview)
                .opacity(canPreview ? 1 : FloodlightMetrics.footerChipDisabledOpacity)
                .accessibilityLabel("Preview")

                Button {
                    boardContext.requestActions()
                } label: {
                    FooterChip(title: "Actions", key: "⌘K")
                }
                .buttonStyle(.plain)
                .background(
                    ClipboardActionsMenuAnchor(
                        commands: commands,
                        clipboardSearch: clipboardSearch,
                        boardContext: boardContext,
                        pasteLabel: pasteLabel
                    )
                )
                .accessibilityLabel("Actions")
            }
        }
        .padding(.horizontal, FloodlightMetrics.clipboardInspectorPadding)
        .frame(height: FloodlightMetrics.clipboardFooterHeight)
        .background(Color.secondary.opacity(FloodlightMetrics.clipboardFooterWashOpacity))
    }

    /// The published flag, never the preview action — asking that here
    /// stats the disk and writes Quick Look's temporary file on every pass
    /// of the footer's body (#72).
    private var canPreview: Bool {
        clipboardSearch.isSelectionPreviewable
    }
}

/// A footer affordance's label beside its key hint — the one capsule shape
/// `ClipboardFooterBar`'s three buttons share, so their fonts and paddings
/// can never drift apart from each other.
private struct FooterChip: View {
    let title: String
    let key: String

    var body: some View {
        HStack(spacing: FloodlightMetrics.clipboardInlineSpacing) {
            Text(title)
                .font(FloodlightMetrics.Typography.footerChip)
            Text(key)
                .font(FloodlightMetrics.Typography.footerChipKey)
                .padding(.horizontal, FloodlightMetrics.footerKeyHorizontalPadding)
                .padding(.vertical, 1)
                .background(Color.secondary.opacity(FloodlightMetrics.footerKeyFillOpacity))
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: FloodlightMetrics.footerKeyCornerRadius,
                        style: .continuous
                    )
                )
        }
        .padding(.horizontal, FloodlightMetrics.footerChipHorizontalPadding)
        .padding(.vertical, FloodlightMetrics.footerChipVerticalPadding)
        .background(Color.secondary.opacity(FloodlightMetrics.footerChipFillOpacity))
        .clipShape(Capsule())
    }
}
