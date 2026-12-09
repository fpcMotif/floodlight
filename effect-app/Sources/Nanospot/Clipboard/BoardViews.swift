import AppKit
import EffectSwiftUI
import SwiftUI

@MainActor
func clipboardViews(history: ClipboardHistory) -> [NativeViewRegistration] {
    [
        NativeViewRegistration(name: "BoardList") { (props: BoardListProps, emit: @escaping @MainActor (BoardListEvent) -> Void) in
            BoardList(history: history, props: props, emit: emit)
        },
        NativeViewRegistration(name: "BoardInspector") { (props: BoardInspectorProps, _: @escaping @MainActor (Never) -> Void) in
            BoardInspector(history: history, id: props.id)
        },
    ]
}

struct BoardListProps: Decodable {
    let entries: [ClipEntry]
    let selected: Int
}

enum BoardListEvent: Encodable, Equatable {
    case select(Int)
    case open(Int)

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .select(let index): try container.encode(index, forKey: Key(stringValue: "select"))
        case .open(let index): try container.encode(index, forKey: Key(stringValue: "open"))
        }
    }
}

struct BoardInspectorProps: Decodable {
    let id: Int64?
}

enum BoardMetrics {
    static let listWidth: CGFloat = 320
    static let rowHeight: CGFloat = 58
    static let rowRadius: CGFloat = 12
    static let iconSize: CGFloat = 38
    static let iconRadius: CGFloat = 9
    static let titleSize: CGFloat = 15
    static let subtitleSize: CGFloat = 11.5
    static let pinSize: CGFloat = 9
    static let bodySize: CGFloat = 12.5
    static let inspectorRowSize: CGFloat = 12
    static let captionSize: CGFloat = 10.5
    static let mediaHeight: CGFloat = 180
    static let swatchHeight: CGFloat = 72
    static let infoLabelWidth: CGFloat = 84
    static let edge: CGFloat = 14
    static let pad: CGFloat = 8
    static let plainLines = 40
    static let linkLines = 6
    static let codeLines = 40
    static let lineBytes = 200
    static let textPreviewBytes = 16 * 1024
    static let previewDelay: Duration = .milliseconds(150)
}

struct BoardList: View {
    let history: ClipboardHistory
    let props: BoardListProps
    let emit: @MainActor (BoardListEvent) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(Array(props.entries.enumerated()), id: \.element.id) { index, entry in
                        BoardRow(history: history, entry: entry, selected: index == props.selected)
                            .id(entry.id)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { emit(.open(index)) }
                            .onTapGesture { emit(.select(index)) }
                    }
                }
                .padding(.horizontal, 6)
            }
            .frame(width: BoardMetrics.listWidth)
            .onChange(of: props.selected, initial: true) { _, selected in
                guard props.entries.indices.contains(selected) else { return }
                proxy.scrollTo(props.entries[selected].id)
            }
        }
    }
}

private struct BoardRow: View {
    let history: ClipboardHistory
    let entry: ClipEntry
    let selected: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 10) {
            EntryIcon(history: history, entry: entry)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.system(size: BoardMetrics.titleSize, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 4) {
                    if entry.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: BoardMetrics.pinSize, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(entry.subtitle)
                        .font(.system(size: BoardMetrics.subtitleSize, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: BoardMetrics.rowHeight)
        .background(
            RoundedRectangle(cornerRadius: BoardMetrics.rowRadius, style: .continuous)
                .fill(Color.primary.opacity(selected ? (colorScheme == .dark ? 0.12 : 0.08) : 0))
        )
    }
}

private struct EntryIcon: View {
    let history: ClipboardHistory
    let entry: ClipEntry

    var body: some View {
        Group {
            switch entry.kind {
            case .image:
                if let image = history.thumbnail(entry.id) {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else {
                    tile("photo", .secondary)
                }
            case .link: tile("link", .blue)
            case .code: tile("curlybraces", .cyan)
            case .plain: tile("doc.text", .secondary)
            case .color:
                if let color = ClipColor(hex: entry.title.trimmingCharacters(in: .whitespaces)) {
                    RoundedRectangle(cornerRadius: BoardMetrics.iconRadius, style: .continuous)
                        .fill(color.swatch)
                        .overlay(RoundedRectangle(cornerRadius: BoardMetrics.iconRadius, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
                } else {
                    tile("paintpalette", .secondary)
                }
            case .file, .path:
                if let path = history.entry(entry.id)?.filePath {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().aspectRatio(contentMode: .fit)
                } else {
                    tile("doc", .secondary)
                }
            }
        }
        .frame(width: BoardMetrics.iconSize, height: BoardMetrics.iconSize)
    }

    private func tile(_ symbol: String, _ style: some ShapeStyle) -> some View {
        RoundedRectangle(cornerRadius: BoardMetrics.iconRadius, style: .continuous)
            .fill(style.opacity(0.14))
            .overlay(Image(systemName: symbol).font(.system(size: BoardMetrics.iconSize * 0.5)).foregroundStyle(style))
    }
}

extension ClipColor {
    var swatch: Color {
        Color(.sRGB, red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255, opacity: Double(alpha ?? 255) / 255)
    }
}

private enum InspectorPayload {
    case none
    case picture(NSImage)
    case text(String)
}

private struct FileFacts {
    var exists = false
    var isDirectory = false
    var size: Int?

    init(path: String?) {
        guard let path, let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return }
        exists = true
        isDirectory = attributes[.type] as? FileAttributeType == .typeDirectory
        let bytes = (attributes[.size] as? NSNumber)?.intValue ?? 0
        size = !isDirectory && bytes > 0 ? bytes : nil
    }
}

struct BoardInspector: View {
    let history: ClipboardHistory
    let id: Int64?
    @State private var payload: InspectorPayload = .none
    @State private var payloadID: Int64?

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: BoardMetrics.edge) {
                if let id, let entry = history.entry(id) {
                    preview(entry)
                    Divider()
                    information(entry)
                } else {
                    Text("Select an entry")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(BoardMetrics.edge)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color.primary.opacity(0.03))
        .task(id: id) {
            if payloadID != id { payload = .none }
            guard let id else { return }
            try? await Task.sleep(for: BoardMetrics.previewDelay)
            guard !Task.isCancelled, let entry = history.entry(id) else { return }
            payload = load(entry)
            payloadID = id
        }
    }

    private var shownPayload: InspectorPayload { payloadID == id ? payload : .none }

    private func load(_ entry: HistoryEntry) -> InspectorPayload {
        if entry.kind == .image {
            return history.imageData(entry.id).flatMap(NSImage.init(data:)).map(InspectorPayload.picture) ?? .none
        }
        guard let path = entry.filePath else { return .none }
        let facts = FileFacts(path: path)
        guard let size = facts.size else { return .none }
        let ext = (path as NSString).pathExtension.lowercased()
        if ClipFileType.imageExtensions.contains(ext), size <= ClipCapture.maxImageBytes {
            return NSImage(contentsOfFile: path).map(InspectorPayload.picture) ?? .none
        }
        if ClipFileType.textExtensions.contains(ext), let handle = FileHandle(forReadingAtPath: path) {
            defer { try? handle.close() }
            let data = (try? handle.read(upToCount: BoardMetrics.textPreviewBytes)) ?? Data()
            return .text(String(decoding: data, as: UTF8.self))
        }
        return .none
    }

    @ViewBuilder
    private func preview(_ entry: HistoryEntry) -> some View {
        let title = Text(entry.title).font(.system(size: BoardMetrics.titleSize, weight: .semibold)).lineLimit(2)
        if entry.kind == .image {
            mediaBox(shownPayload.picture ?? history.thumbnail(entry.id))
            title
        } else if entry.filePath != nil {
            switch shownPayload {
            case .picture(let image): mediaBox(image)
            case .text(let text): CodeLines(text: text)
            case .none: EmptyView()
            }
            title
        } else {
            switch entry.content {
            case .link(let domain):
                HStack(spacing: 4) {
                    Image(systemName: "link").foregroundStyle(.blue)
                    Text(domain)
                }
                .font(.system(size: BoardMetrics.inspectorRowSize, weight: .semibold))
                Text(shownHead(entry.text, lines: BoardMetrics.linkLines))
                    .font(.system(size: BoardMetrics.inspectorRowSize).monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(BoardMetrics.linkLines)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(BoardMetrics.pad)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            case .color(let color):
                RoundedRectangle(cornerRadius: BoardMetrics.rowRadius, style: .continuous)
                    .fill(color.swatch)
                    .overlay(RoundedRectangle(cornerRadius: BoardMetrics.rowRadius, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
                    .frame(height: BoardMetrics.swatchHeight)
                HStack(spacing: 10) {
                    Text(entry.text.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.system(size: 13, weight: .medium).monospaced())
                    Text(color.rgbDescription)
                        .font(.system(size: BoardMetrics.inspectorRowSize).monospaced())
                        .foregroundStyle(.secondary)
                }
            case .code(let language):
                Text(language)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                CodeLines(text: entry.text)
            case .plain, .path:
                Text(shownHead(entry.text, lines: BoardMetrics.plainLines))
                    .font(.system(size: BoardMetrics.bodySize))
                    .lineLimit(BoardMetrics.plainLines)
                    .textSelection(.enabled)
            }
        }
    }

    private func mediaBox(_ image: NSImage?) -> some View {
        RoundedRectangle(cornerRadius: BoardMetrics.rowRadius, style: .continuous)
            .fill(Color.primary.opacity(0.05))
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: "photo").font(.system(size: 32)).foregroundStyle(.tertiary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: BoardMetrics.rowRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: BoardMetrics.rowRadius, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
            .frame(height: BoardMetrics.mediaHeight)
    }

    private func information(_ entry: HistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: BoardMetrics.pad) {
            Text("Information")
                .font(.system(size: BoardMetrics.subtitleSize, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 2)
            ForEach(Array(InspectorFacts.rows(for: entry).enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(row.label)
                        .foregroundStyle(.secondary)
                        .frame(width: BoardMetrics.infoLabelWidth, alignment: .trailing)
                    Text(row.value)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.system(size: BoardMetrics.inspectorRowSize))
            }
        }
    }
}

private extension InspectorPayload {
    var picture: NSImage? {
        if case .picture(let image) = self { return image }
        return nil
    }
}

enum InspectorFacts {
    /// The Information rows that apply to `entry`, in display order.
    static func rows(for entry: HistoryEntry) -> [(label: String, value: String)] {
        var rows: [(label: String, value: String)] = [("Source", entry.source.name)]
        if entry.kind == .image {
            rows.append(("Type", "Image"))
            rows.append(("Dimensions", "\(entry.width) \u{00D7} \(entry.height)"))
            rows.append(("Size", ByteCountFormatter.string(fromByteCount: Int64(entry.byteCount), countStyle: .file)))
        } else if let path = entry.filePath {
            let facts = FileFacts(path: path)
            rows.append(("Type", ClipFileType.name(path: path, isDirectory: facts.isDirectory)))
            if let size = facts.size { rows.append(("Size", ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))) }
        } else {
            switch entry.content {
            case .link: rows.append(("Type", "Link"))
            case .code: rows.append(("Type", "Code"))
            case .color(let color):
                rows.append(("Type", "Color"))
                rows.append(("RGB", color.rgbDescription))
            case .plain, .path: rows.append(("Type", "Text"))
            }
            let counts = TextCounts(entry.text)
            rows.append(("Characters", "\(counts.characters)"))
            rows.append(("Words", "\(counts.words)"))
            if counts.lines > 1 { rows.append(("Lines", "\(counts.lines)")) }
        }
        rows.append(("Copied", detailedDate(entry.createdAt)))
        if let pinnedAt = entry.pinnedAt { rows.append(("Pinned", detailedDate(pinnedAt))) }
        if let path = entry.filePath { rows.append(("Path", path)) }
        return rows
    }

    /// "Today at 3:03 PM", "Yesterday at 3:03 PM", else the date and time.
    static func detailedDate(_ seconds: Double) -> String {
        let date = Date(timeIntervalSince1970: seconds)
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return "Today at \(time)" }
        if calendar.isDateInYesterday(date) { return "Yesterday at \(time)" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

private struct CodeLines: View {
    let text: String

    var body: some View {
        let all = text.split(separator: "\n", omittingEmptySubsequences: false)
        let lines = all.prefix(BoardMetrics.codeLines)
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                HStack(alignment: .firstTextBaseline, spacing: BoardMetrics.pad) {
                    Text("\(index + 1)")
                        .font(.system(size: BoardMetrics.captionSize).monospaced())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 10, alignment: .trailing)
                    Text(line.isEmpty ? " " : shownHead(String(line), lines: 1).trimmingCharacters(in: CharacterSet(charactersIn: "\r")))
                        .font(.system(size: BoardMetrics.subtitleSize).monospaced())
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            if all.count > lines.count {
                Text("Preview truncated")
                    .font(.system(size: BoardMetrics.captionSize, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(BoardMetrics.pad)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// At most `lines` × 200 UTF-8 bytes, cut on a character boundary.
func shownHead(_ text: String, lines: Int) -> String {
    let limit = lines * BoardMetrics.lineBytes
    guard text.utf8.count > limit else { return text }
    var out = ""
    var bytes = 0
    for character in text {
        bytes += character.utf8.count
        if bytes > limit { break }
        out.append(character)
    }
    return out
}
