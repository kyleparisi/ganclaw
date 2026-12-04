import SwiftUI

/// Collects the frames of horizontally scrollable tables inside a MessageRow's
/// `"messageRow"` coordinate space so iOS swipe-to-reply ignores drags that
/// start inside a table.
struct TableFramesKey: PreferenceKey {
    static var defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value.append(contentsOf: nextValue())
    }
}

/// Identifies one presentation of TableDetailSheet so SwiftUI never reuses
/// previous mode/selection state across separate Expand or Read Full Screen opens.
struct ReaderSession: Identifiable {
    let id = UUID()
    var tableIndex: Int?
    var mode: TableDetailSheet.Mode
}

/// Inline horizontally-scrolling Markdown table card matching CopyBlock's styling,
/// with one-tap Expand (full-screen 2D viewer + full-message reader) and Copy.
struct TableBlock: View {
    var table: MarkdownTable
    var tableIndex: Int
    var blockID: String
    var fullMessageText: String?
    var messageID: Int64
    var onExpand: ((Int) -> Void)?

    @Environment(AppStore.self) private var store
    @State private var readerSession: ReaderSession?

    private var summary: String {
        let count = table.rows.count
        return "Table · \(count) \(count == 1 ? "row" : "rows")"
    }

    var body: some View {
        let copied = store.state.copiedBlock == blockID
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "tablecells")
                        .font(.system(size: 11, weight: .semibold))
                    Text(summary)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(Theme.muted)
                Spacer(minLength: 4)
                CButton("table.expand.\(blockID)") {
                    if let onExpand {
                        onExpand(tableIndex)
                    } else {
                        readerSession = ReaderSession(tableIndex: tableIndex, mode: .table)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Expand")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 10).frame(minHeight: 30)
                    .background(Theme.card, in: Capsule())
                    .overlay(Capsule().stroke(Theme.line))
                    .foregroundStyle(Theme.ink)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Expand table")

                CButton("copy.\(blockID)") {
                    store.copy(table.raw, block: blockID, label: "Table")
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .semibold))
                        Text(copied ? "Copied" : "Copy")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 10).frame(minHeight: 30)
                    .background(copied ? Theme.teal : Theme.card, in: Capsule())
                    .overlay(Capsule().stroke(copied ? .clear : Theme.line))
                    .foregroundStyle(copied ? .white : Theme.ink)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copied ? "Copied Table" : "Copy Table")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Theme.ground)

            Theme.lineSoft.frame(height: 1)

            ScrollView(.horizontal, showsIndicators: true) {
                MarkdownTableGrid(table: table, maxColumnWidth: 210, compact: true)
            }
            .fixedSize(horizontal: false, vertical: true)
            .background(Theme.card)
            .background(GeometryReader { g in
                Color.clear.preference(key: TableFramesKey.self, value: [g.frame(in: .named("messageRow"))])
            })
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line))
        .accessibilityElement(children: .contain)
        .control("table.\(blockID)")
        #if os(iOS)
        .fullScreenCover(item: $readerSession) { session in
            TableDetailSheet(
                fallbackTable: table,
                initialTableIndex: session.tableIndex,
                fullMessageText: fullMessageText,
                messageID: messageID,
                initialMode: session.mode
            )
            .id(session.id)
            .environment(store)
        }
        #else
        .sheet(item: $readerSession) { session in
            TableDetailSheet(
                fallbackTable: table,
                initialTableIndex: session.tableIndex,
                fullMessageText: fullMessageText,
                messageID: messageID,
                initialMode: session.mode
            )
            .id(session.id)
            .environment(store)
            .frame(minWidth: 720, idealWidth: 960, minHeight: 500, idealHeight: 680)
        }
        #endif
    }
}

/// Renders a MarkdownTable using SwiftUI Grid so columns auto-size across header
/// and body rows while bounding long text columns cleanly.
struct MarkdownTableGrid: View {
    var table: MarkdownTable
    var maxColumnWidth: CGFloat
    var compact: Bool

    private var minColumnWidth: CGFloat { compact ? 64 : 88 }
    private var horizontalPad: CGFloat { compact ? 11 : 14 }
    private var verticalPad: CGFloat { compact ? 8 : 10 }

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(table.headers.enumerated()), id: \.offset) { col, header in
                    cellText(header, isHeader: true, col: col)
                        .background(Theme.segment.opacity(0.65))
                        .overlay(alignment: .trailing) { columnRule(col) }
                }
            }
            if !table.rows.isEmpty {
                Theme.line.frame(height: 1)
                    .gridCellUnsizedAxes(.horizontal)
            }
            ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIdx, row in
                GridRow {
                    ForEach(0..<table.headers.count, id: \.self) { col in
                        let value = col < row.count ? row[col] : ""
                        cellText(value, isHeader: false, col: col)
                            .background(rowIdx.isMultiple(of: 2) ? Theme.card : Theme.ground.opacity(0.55))
                            .overlay(alignment: .trailing) { columnRule(col) }
                    }
                }
                if rowIdx < table.rows.count - 1 {
                    Theme.lineSoft.frame(height: 1)
                        .gridCellUnsizedAxes(.horizontal)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func cellText(_ raw: String, isHeader: Bool, col: Int) -> some View {
        let normalized = MarkdownTable.normalizeLineBreaks(raw)
        Text(inlineMarkdown(normalized))
            .font(.system(size: isHeader ? (compact ? 12.5 : 13.5) : (compact ? 13 : 14), weight: isHeader ? .semibold : .regular))
            .foregroundStyle(isHeader ? Theme.text2 : Theme.ink)
            .tint(Theme.blue)
            .multilineTextAlignment(textAlignment(for: col))
            .lineSpacing(2)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: maxColumnWidth, alignment: cellAlignment(for: col))
            .padding(.horizontal, horizontalPad)
            .padding(.vertical, verticalPad)
            .frame(minWidth: minColumnWidth, maxWidth: .infinity, maxHeight: .infinity, alignment: cellAlignment(for: col))
    }

    @ViewBuilder
    private func columnRule(_ col: Int) -> some View {
        if col < table.headers.count - 1 {
            Theme.lineSoft.opacity(0.8).frame(width: 1)
        }
    }

    private func alignment(for col: Int) -> TableAlignment {
        guard col < table.alignments.count else { return .leading }
        return table.alignments[col]
    }

    private func textAlignment(for col: Int) -> TextAlignment {
        switch alignment(for: col) {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    private func cellAlignment(for col: Int) -> Alignment {
        switch alignment(for: col) {
        case .leading: .topLeading
        case .center: .top
        case .trailing: .topTrailing
        }
    }
}

/// Full-screen viewer for digging into a wide table (2D scroll + CSV/Markdown copy)
/// or reading the entire message edge-to-edge without chat bubble width limits.
struct TableDetailSheet: View {
    enum Mode: String, CaseIterable {
        case table = "Table"
        case message = "Full Message"
    }

    var fallbackTable: MarkdownTable?
    var fullMessageText: String?
    var messageID: Int64

    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTableIndex: Int?
    @State private var mode: Mode

    init(fallbackTable: MarkdownTable?, initialTableIndex: Int?, fullMessageText: String?, messageID: Int64, initialMode: Mode) {
        self.fallbackTable = fallbackTable
        self.fullMessageText = fullMessageText
        self.messageID = messageID
        _selectedTableIndex = State(initialValue: initialTableIndex)
        _mode = State(initialValue: (initialTableIndex == nil && fallbackTable == nil) ? .message : initialMode)
    }

    private var currentMessageText: String? {
        store.state.liveMessageText(id: messageID) ?? fullMessageText
    }

    private var activeTable: MarkdownTable? {
        if let idx = selectedTableIndex, let text = currentMessageText,
           let live = Segment.table(at: idx, in: text) {
            return live
        }
        return fallbackTable
    }

    private var hasExtraMessageContent: Bool {
        guard let text = currentMessageText, !text.isEmpty else { return false }
        let segments = Segment.parse(text)
        if activeTable == nil { return true }
        return segments.count > 1
    }

    private var titleText: String {
        if mode == .table, let table = activeTable {
            return "Table · \(table.headers.count) × \(table.rows.count)"
        }
        return "Full Message"
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            actionBar
            Theme.line.frame(height: 1)
            content
        }
        .background(Theme.ground.ignoresSafeArea())
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(titleText)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .control("reader.title", label: titleText)
            Spacer()
            CButton("reader.close") { dismiss() } label: {
                Text("Done")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).frame(height: 34)
                    .background(Theme.ink, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close reader")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Theme.card)
    }

    private var actionBar: some View {
        HStack(spacing: 8) {
            if activeTable != nil && hasExtraMessageContent {
                HStack(spacing: 2) {
                    modePill(.table, id: "reader.mode.table")
                    modePill(.message, id: "reader.mode.message")
                }
                .padding(3)
                .background(Theme.segment, in: Capsule())
            }
            Spacer(minLength: 4)
            if mode == .table, let table = activeTable {
                copyPill(
                    id: "reader.copy.md",
                    blockID: "reader.\(messageID).md",
                    label: "Markdown",
                    toastLabel: "Markdown table",
                    text: table.raw
                )
                copyPill(
                    id: "reader.copy.csv",
                    blockID: "reader.\(messageID).csv",
                    label: "CSV",
                    toastLabel: "CSV",
                    text: table.csv
                )
            } else if let text = currentMessageText, !text.isEmpty {
                copyPill(
                    id: "reader.copy.message",
                    blockID: "reader.\(messageID).message",
                    label: "Copy",
                    toastLabel: "Message",
                    text: text
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Theme.ground)
    }

    private func modePill(_ target: Mode, id: String) -> some View {
        let selected = mode == target
        return CButton(id) { mode = target } label: {
            Text(target.rawValue)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(selected ? Theme.ink : Theme.muted)
                .padding(.horizontal, 11).frame(height: 28)
                .background(selected ? Theme.card : .clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func copyPill(id: String, blockID: String, label: String, toastLabel: String, text: String) -> some View {
        let copied = store.state.copiedBlock == blockID
        return CButton(id) {
            store.copy(text, block: blockID, label: toastLabel)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .semibold))
                Text(copied ? "Copied" : label)
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .padding(.horizontal, 11).frame(height: 30)
            .background(copied ? Theme.teal : Theme.card, in: Capsule())
            .overlay(Capsule().stroke(copied ? .clear : Theme.line))
            .foregroundStyle(copied ? .white : Theme.ink)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var content: some View {
        if mode == .table, let table = activeTable {
            GeometryReader { geo in
                ScrollView([.horizontal, .vertical], showsIndicators: true) {
                    MarkdownTableGrid(table: table, maxColumnWidth: 320, compact: false)
                        .background(Theme.card)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Theme.line))
                        .padding(16)
                        .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .topLeading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let text = currentMessageText {
            ScrollView(.vertical, showsIndicators: true) {
                MessageContent(
                    text: text,
                    messageID: messageID,
                    onExpandTable: { pickedIndex in
                        selectedTableIndex = pickedIndex
                        mode = .table
                    }
                )
                .frame(maxWidth: 920, alignment: .leading)
                .padding(16)
                .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.line))
                .padding(16)
                .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
