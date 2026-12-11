import AppKit
import FloodlightEngine
import SwiftUI

struct ClipboardInspectorPane: View {
    let snapshot: ClipboardInspector?
    /// Reads a captured entry's full-size image bytes. Called off the main
    /// actor, once per entry, and only after the thumbnail is already on
    /// screen. Left unset by the rendering tests, which assert on what the
    /// snapshot alone can draw.
    var imagePayloadProvider: (@Sendable (String) -> Data?)?

    var body: some View {
        Group {
            if let snapshot {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(
                        alignment: .leading,
                        spacing: FloodlightMetrics.clipboardInspectorPadding
                    ) {
                        contentPreview(snapshot)
                            .frame(maxWidth: .infinity, alignment: .topLeading)

                        Divider().opacity(FloodlightMetrics.clipboardInspectorDividerOpacity)

                        informationSection(snapshot)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .padding(FloodlightMetrics.clipboardInspectorPadding)
                }
            } else {
                Text("Select an entry")
                    .font(FloodlightMetrics.Typography.emptyState)
                    .foregroundStyle(FloodlightMetrics.placeholderStyle)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Clipboard inspector")
    }

    // MARK: - Content Previews

    @ViewBuilder
    private func contentPreview(_ snapshot: ClipboardInspector) -> some View {
        switch snapshot {
        case let .text(detail):
            textPreview(detail)
        case let .file(detail):
            filePreview(detail)
        case let .image(detail):
            imagePreview(detail)
        }
    }

    @ViewBuilder
    private func textPreview(_ detail: ClipboardInspector.TextDetail) -> some View {
        switch detail.contentType {
        case .link:
            VStack(alignment: .leading, spacing: FloodlightMetrics.clipboardPreviewSpacing) {
                HStack(spacing: FloodlightMetrics.clipboardCompactSpacing) {
                    Image(systemName: "link")
                        .font(FloodlightMetrics.Typography.inspectorLinkHeader)
                        .foregroundStyle(.blue)
                    if let domain = detail.domain {
                        Text(domain)
                            .font(FloodlightMetrics.Typography.inspectorLinkHeader)
                            .foregroundStyle(.primary)
                    }
                }
                Text(detail.body)
                    .font(FloodlightMetrics.Typography.inspectorMonospaced)
                    .foregroundStyle(.secondary)
                    .lineLimit(6)
                    .textSelection(.enabled)
                    .padding(FloodlightMetrics.clipboardCardPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        Color.secondary.opacity(FloodlightMetrics.clipboardLinkCardFillOpacity)
                    )
                    .clipShape(
                        RoundedRectangle(
                            cornerRadius: FloodlightMetrics.clipboardCardCornerRadius,
                            style: .continuous
                        )
                    )
            }

        case .color:
            VStack(alignment: .leading, spacing: FloodlightMetrics.clipboardPreviewSpacing) {
                if let components = detail.colorComponents {
                    RoundedRectangle(
                        cornerRadius: FloodlightMetrics.resultRowCornerRadius,
                        style: .continuous
                    )
                    .fill(Color(components: components))
                    .frame(maxWidth: .infinity)
                    .frame(height: FloodlightMetrics.clipboardColorSwatchHeight)
                    .overlay(
                        RoundedRectangle(
                            cornerRadius: FloodlightMetrics.resultRowCornerRadius,
                            style: .continuous
                        )
                        .strokeBorder(
                            Color.white
                                .opacity(FloodlightMetrics.clipboardColorSwatchStrokeOpacity),
                            lineWidth: 1
                        )
                    )
                    HStack(spacing: FloodlightMetrics.clipboardSwatchLabelSpacing) {
                        Text(detail.body)
                            .font(FloodlightMetrics.Typography.inspectorColorValue)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                        Text(components.rgbDescription)
                            .font(FloodlightMetrics.Typography.inspectorMonospaced)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                } else {
                    Text(detail.body)
                        .font(FloodlightMetrics.Typography.inspectorColorValue)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
            }

        case .code:
            VStack(alignment: .leading, spacing: FloodlightMetrics.clipboardCompactSpacing) {
                if let lang = detail.codeLanguage {
                    Text(lang)
                        .font(FloodlightMetrics.Typography.inspectorLanguageBadge)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, FloodlightMetrics.clipboardCompactSpacing)
                        .padding(.vertical, FloodlightMetrics.clipboardHairlinePadding)
                        .background(
                            Color.secondary.opacity(FloodlightMetrics.footerChipFillOpacity)
                        )
                        .clipShape(Capsule())
                }
                numberedCodeBlock(detail.body, lineCount: detail.lineCount)
            }

        case .text:
            Text(detail.body)
                .font(FloodlightMetrics.Typography.inspectorBody)
                .foregroundStyle(.primary)
                .lineSpacing(FloodlightMetrics.clipboardTextLineSpacing)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func numberedCodeBlock(_ body: String, lineCount: Int) -> some View {
        let limit = FileTextPreviewDecoder.maxPreviewLines
        return NumberedCodeLines(
            lines: ClipboardInspector.codeLines(body, limit: limit),
            isTruncated: lineCount > limit
        )
    }

    private func filePreview(_ detail: ClipboardInspector.FileDetail) -> some View {
        VStack(alignment: .leading, spacing: FloodlightMetrics.clipboardPreviewSpacing) {
            if detail.isImage || detail.isVideo {
                FileMediaPreview(url: detail.fileURL)
                    .id(detail.fileURL)
            } else if detail.isText {
                FileTextPreviewContainer(url: detail.fileURL, isCode: detail.isCode)
                    .id(detail.fileURL)
            }
            previewTitle(detail.name)
        }
    }

    private func imagePreview(_ detail: ClipboardInspector.ImageDetail) -> some View {
        VStack(alignment: .leading, spacing: FloodlightMetrics.clipboardPreviewSpacing) {
            CapturedImagePreview(detail: detail, payloadProvider: imagePayloadProvider)
                .id(detail.entryID)
            previewTitle(detail.name)
        }
    }

    /// The file or image name under its preview. One font for every kind —
    /// a folder and a screenshot are the same rank of thing here.
    private func previewTitle(_ name: String) -> some View {
        Text(name)
            .font(FloodlightMetrics.Typography.inspectorTitle)
            .foregroundStyle(.primary)
            .lineLimit(2)
    }

    // MARK: - Information Section

    private func informationSection(_ snapshot: ClipboardInspector) -> some View {
        VStack(alignment: .leading, spacing: FloodlightMetrics.clipboardInfoRowSpacing) {
            Text("Information")
                .font(FloodlightMetrics.Typography.inspectorSectionLabel)
                .foregroundStyle(.secondary)
                .padding(.bottom, FloodlightMetrics.clipboardHairlinePadding)

            switch snapshot {
            case let .text(detail):
                infoRow(label: "Source") {
                    sourceAppValue(name: detail.sourceApp, bundleID: detail.sourceAppBundleID)
                }
                infoRow(label: "Type", value: detail.contentType.rawValue)
                if let domain = detail.domain {
                    infoRow(label: "Domain", value: domain)
                }
                if let components = detail.colorComponents {
                    infoRow(label: "RGB", value: components.rgbDescription)
                }
                infoRow(label: "Characters", value: "\(detail.characterCount)")
                infoRow(label: "Words", value: "\(detail.wordCount)")
                if detail.lineCount > 1 {
                    infoRow(label: "Lines", value: "\(detail.lineCount)")
                }
                infoRow(label: "Copied", value: detail.formattedDate)
                pinnedRow(detail.pinnedAt)

            case let .file(detail):
                infoRow(label: "Source") {
                    sourceAppValue(name: detail.sourceApp, bundleID: detail.sourceAppBundleID)
                }
                infoRow(label: "Type", value: detail.type)
                if let byteCount = detail.byteCount {
                    infoRow(
                        label: "Size",
                        value: UInt64(byteCount).formatted(.byteCount(style: .file))
                    )
                }
                infoRow(label: "Copied", value: detail.formattedDate)
                pinnedRow(detail.pinnedAt)
                infoRow(label: "Path", value: detail.path)

            case let .image(detail):
                infoRow(label: "Source") {
                    sourceAppValue(name: detail.sourceApp, bundleID: detail.sourceAppBundleID)
                }
                infoRow(label: "Type", value: "Image")
                infoRow(label: "Dimensions", value: "\(detail.width) × \(detail.height)")
                infoRow(
                    label: "Size",
                    value: UInt64(detail.byteCount).formatted(.byteCount(style: .file))
                )
                infoRow(label: "Format", value: "PNG Image")
                infoRow(label: "Copied", value: detail.formattedDate)
                pinnedRow(detail.pinnedAt)
            }
        }
    }

    @ViewBuilder
    private func pinnedRow(_ pinnedAt: Date?) -> some View {
        if let pinnedAt {
            infoRow(label: "Pinned") {
                HStack(spacing: FloodlightMetrics.clipboardInlineSpacing) {
                    Image(systemName: "pin.fill")
                        .font(FloodlightMetrics.Typography.inspectorPinIcon)
                        .foregroundStyle(.orange)
                    Text(ClipboardInspector.formattedDetailedDate(pinnedAt))
                        .font(FloodlightMetrics.Typography.inspectorRow)
                        .foregroundStyle(.primary)
                }
            }
        }
    }

    private func infoRow(label: String, value: String) -> some View {
        infoRow(label: label) {
            Text(value)
                .font(FloodlightMetrics.Typography.inspectorRow)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    /// Labels sit in a fixed right-aligned column, values start where the
    /// labels end — the Finder Get Info layout. A right-aligned value at
    /// the far edge of a 480 pt column left a gap the eye had to jump.
    private func infoRow(label: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(
            alignment: .firstTextBaseline,
            spacing: FloodlightMetrics.clipboardInfoColumnSpacing
        ) {
            Text(label)
                .font(FloodlightMetrics.Typography.inspectorRow)
                .foregroundStyle(.secondary)
                .frame(width: FloodlightMetrics.clipboardInfoLabelWidth, alignment: .trailing)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private func sourceAppValue(name: String, bundleID: String?) -> some View {
        HStack(spacing: FloodlightMetrics.clipboardCompactSpacing) {
            if let icon = AppIconCache.shared.icon(for: bundleID) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(
                        width: FloodlightMetrics.clipboardSourceIconSize,
                        height: FloodlightMetrics.clipboardSourceIconSize
                    )
                    .clipShape(
                        RoundedRectangle(
                            cornerRadius: FloodlightMetrics.clipboardSourceIconCornerRadius,
                            style: .continuous
                        )
                    )
            } else {
                Image(systemName: "app.dashed")
                    .font(FloodlightMetrics.Typography.inspectorRow)
                    .foregroundStyle(.secondary)
            }
            Text(name)
                .font(FloodlightMetrics.Typography.inspectorRow)
                .foregroundStyle(.primary)
        }
    }
}

/// The rounded backing every media preview sits on, so a transparent PNG
/// or a letterboxed thumbnail reads as a picture on a surface rather than
/// pixels floating over the inspector.
private struct MediaWell<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack(alignment: .center) {
            RoundedRectangle(
                cornerRadius: FloodlightMetrics.resultRowCornerRadius,
                style: .continuous
            )
            .fill(Color.secondary.opacity(FloodlightMetrics.clipboardPreviewWellFillOpacity))
            .frame(
                maxWidth: .infinity,
                minHeight: FloodlightMetrics.clipboardMediaWellMinHeight,
                maxHeight: FloodlightMetrics.clipboardMediaWellMaxHeight
            )

            content()
                .frame(
                    maxWidth: .infinity,
                    maxHeight: FloodlightMetrics.clipboardMediaWellMaxHeight
                )
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: FloodlightMetrics.resultRowCornerRadius,
                        style: .continuous
                    )
                )
        }
    }
}

/// Holds a picture's shape while its pixels decode, so the real image
/// filling in never resizes the pane under the reader's eye. With no shape
/// to hold — a video, an unreadable file — it falls back to the well's own
/// minimum height.
private struct MediaPlaceholder: View {
    let pixelSize: CGSize?

    var body: some View {
        Group {
            if let pixelSize, pixelSize.width > 0, pixelSize.height > 0 {
                Color.clear
                    .aspectRatio(pixelSize.width / pixelSize.height, contentMode: .fit)
            } else {
                Color.clear
            }
        }
        .overlay(ProgressView().controlSize(.small))
        .accessibilityLabel("Loading preview")
    }
}

/// A copied image or video file's preview. The header probe gives the
/// placeholder the picture's real shape at once, and the pixels land
/// asynchronously — as the video path always did. Decoding the file
/// synchronously in this initializer to head off a flicker is what made
/// arrowing onto a copied screenshot hitch instead (#72).
private struct FileMediaPreview: View {
    let url: URL
    @State private var thumbnail: NSImage?
    private let placeholderSize: CGSize?
    private let isVideo: Bool

    init(url: URL) {
        self.url = url
        _thumbnail = State(initialValue: FileThumbnailCache.shared.cachedThumbnail(for: url))
        placeholderSize = FileThumbnailCache.shared.placeholderPixelSize(for: url)
        isVideo = FileThumbnailCache.isVideo(url)
    }

    var body: some View {
        MediaWell {
            if let thumbnail {
                ZStack {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .scaledToFit()
                    if isVideo {
                        Image(systemName: "play.circle.fill")
                            .font(FloodlightMetrics.Typography.inspectorMediaPlayIcon)
                            .foregroundStyle(
                                .white.opacity(FloodlightMetrics.clipboardMediaPlayIconOpacity)
                            )
                            .shadow(radius: FloodlightMetrics.clipboardMediaPlayShadowRadius)
                    }
                }
            } else {
                MediaPlaceholder(pixelSize: placeholderSize)
            }
        }
        .task(id: url) {
            guard thumbnail == nil else { return }
            thumbnail = await FileThumbnailCache.shared.thumbnail(for: url)
        }
    }
}

/// The board's captured-image preview: the stored thumbnail immediately,
/// the full-resolution picture once it has been read and decoded off the
/// main actor. Showing the real picture used to mean pulling the whole
/// payload — up to 15 MB — out of SQLite and decoding it during layout, on
/// every republication (#72).
private struct CapturedImagePreview: View {
    let detail: ClipboardInspector.ImageDetail
    let payloadProvider: (@Sendable (String) -> Data?)?
    @State private var fullImage: NSImage?

    init(
        detail: ClipboardInspector.ImageDetail,
        payloadProvider: (@Sendable (String) -> Data?)?
    ) {
        self.detail = detail
        self.payloadProvider = payloadProvider
        _fullImage = State(
            initialValue: ClipboardImageCache.shared.cachedFullImage(entryID: detail.entryID)
        )
    }

    var body: some View {
        Group {
            if let image = fullImage ?? thumbnail {
                MediaWell {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                }
            } else if detail.hasFullImage {
                MediaWell {
                    MediaPlaceholder(
                        pixelSize: CGSize(width: detail.width, height: detail.height)
                    )
                }
            }
        }
        .task(id: detail.entryID) {
            guard detail.hasFullImage, fullImage == nil, let payloadProvider else { return }
            let entryID = detail.entryID
            let image = await ClipboardImageCache.shared.fullImage(entryID: entryID) {
                payloadProvider(entryID)
            }
            guard !Task.isCancelled else { return }
            fullImage = image
        }
    }

    private var thumbnail: NSImage? {
        guard let data = detail.thumbnailPNG else { return nil }
        return ClipboardImageCache.shared.thumbnail(entryID: detail.entryID, data: data)
    }
}

/// Truncation footer shared by the numbered-code and readable-text file
/// previews below.
private struct TruncationFooter: View {
    var body: some View {
        Text("Preview truncated")
            .font(FloodlightMetrics.Typography.inspectorFootnote)
            .foregroundStyle(.secondary)
            .padding(.top, FloodlightMetrics.clipboardHairlinePadding)
    }
}

/// The gutter-plus-monospace-line layout shared by pasted-code previews and
/// file-backed code previews.
private struct NumberedCodeLines: View {
    let lines: [String]
    let isTruncated: Bool

    var body: some View {
        let gutterWidth = CGFloat(String(lines.count).count)
            * FloodlightMetrics.clipboardCodeDigitWidth
            + FloodlightMetrics.clipboardCodeGutterPadding
        return VStack(alignment: .leading, spacing: FloodlightMetrics.clipboardCodeLineSpacing) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                HStack(
                    alignment: .firstTextBaseline,
                    spacing: FloodlightMetrics.clipboardPreviewSpacing
                ) {
                    Text("\(index + 1)")
                        .font(FloodlightMetrics.Typography.inspectorCodeLineNumber)
                        .foregroundStyle(.secondary)
                        .frame(width: gutterWidth, alignment: .trailing)
                    Text(line.isEmpty ? " " : line)
                        .font(FloodlightMetrics.Typography.inspectorCodeLine)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            if isTruncated {
                TruncationFooter()
            }
        }
        .textSelection(.enabled)
        .padding(FloodlightMetrics.clipboardCardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(FloodlightMetrics.clipboardPreviewWellFillOpacity))
        .clipShape(
            RoundedRectangle(
                cornerRadius: FloodlightMetrics.clipboardCardCornerRadius,
                style: .continuous
            )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isTruncated ? "Code preview, truncated" : "Code preview")
    }
}

private struct FileTextPreviewContainer: View {
    private enum LoadState: Equatable {
        case loading
        case unavailable
        case loaded(FileTextPreview)
    }

    let url: URL
    let isCode: Bool
    @State private var state: LoadState

    init(url: URL, isCode: Bool) {
        self.url = url
        self.isCode = isCode
        if let preview = FileTextPreviewCache.shared.immediatePreview(for: url) {
            _state = State(initialValue: .loaded(preview))
        } else {
            _state = State(initialValue: .loading)
        }
    }

    var body: some View {
        Group {
            switch state {
            case .loading:
                // A real placeholder, never `EmptyView`: SwiftUI does not run
                // `.task` on a view with no node, so the earlier `if let` with
                // nothing to show at first appearance never read the file.
                RoundedRectangle(
                    cornerRadius: FloodlightMetrics.clipboardCardCornerRadius,
                    style: .continuous
                )
                .fill(Color.secondary.opacity(FloodlightMetrics.clipboardPreviewWellFillOpacity))
                .frame(
                    maxWidth: .infinity,
                    minHeight: FloodlightMetrics.clipboardLoadingPreviewMinHeight
                )
                .overlay(ProgressView().controlSize(.small))
                .accessibilityLabel("Loading preview")
            case .unavailable:
                // Only reachable after the task has run, so the missing host
                // view no longer matters.
                EmptyView()
            case let .loaded(preview):
                if preview.isEmpty {
                    HStack(spacing: FloodlightMetrics.clipboardCompactSpacing) {
                        Image(systemName: "doc.text")
                            .font(FloodlightMetrics.Typography.inspectorEmptyFile)
                            .foregroundStyle(FloodlightMetrics.placeholderStyle)
                        Text("Empty file")
                            .font(FloodlightMetrics.Typography.inspectorEmptyFile)
                            .foregroundStyle(FloodlightMetrics.placeholderStyle)
                    }
                    .padding(FloodlightMetrics.clipboardCardPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        Color.secondary.opacity(FloodlightMetrics.clipboardPreviewWellFillOpacity)
                    )
                    .clipShape(
                        RoundedRectangle(
                            cornerRadius: FloodlightMetrics.clipboardCardCornerRadius,
                            style: .continuous
                        )
                    )
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Empty file")
                } else if isCode {
                    NumberedCodeLines(lines: preview.lines, isTruncated: preview.isTruncated)
                } else {
                    readableTextPreview(preview.lines, isTruncated: preview.isTruncated)
                }
            }
        }
        .task(id: url) {
            guard case .loading = state else { return }
            let preview = await FileTextPreviewCache.shared.preview(for: url)
            guard !Task.isCancelled else { return }
            state = preview.map(LoadState.loaded) ?? .unavailable
        }
    }

    private func readableTextPreview(_ lines: [String], isTruncated: Bool) -> some View {
        VStack(alignment: .leading, spacing: FloodlightMetrics.clipboardTightSpacing) {
            Text(lines.joined(separator: "\n"))
                .font(FloodlightMetrics.Typography.inspectorRow)
                .lineSpacing(FloodlightMetrics.clipboardTextLineSpacing)
                .foregroundStyle(.primary)
                .lineLimit(FileTextPreviewDecoder.maxPreviewLines)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if isTruncated {
                TruncationFooter()
            }
        }
        .padding(FloodlightMetrics.clipboardCardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(FloodlightMetrics.clipboardPreviewWellFillOpacity))
        .clipShape(
            RoundedRectangle(
                cornerRadius: FloodlightMetrics.clipboardCardCornerRadius,
                style: .continuous
            )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isTruncated ? "Text preview, truncated" : "Text preview")
    }
}

private extension Color {
    init(components: ClipboardColorComponents) {
        self.init(
            red: Double(components.red) / 255,
            green: Double(components.green) / 255,
            blue: Double(components.blue) / 255,
            opacity: components.alpha.map { Double($0) / 255 } ?? 1
        )
    }
}
