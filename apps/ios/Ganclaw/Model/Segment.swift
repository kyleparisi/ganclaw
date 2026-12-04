import Foundation

/// Column alignment parsed from a GFM Markdown table delimiter row.
enum TableAlignment: Equatable, Hashable {
    case leading
    case center
    case trailing
}

/// A GitHub-Flavored Markdown pipe table parsed out of message text.
struct MarkdownTable: Equatable, Hashable {
    var headers: [String]
    var alignments: [TableAlignment]
    var rows: [[String]]
    /// Original Markdown table lines, preserved for lossless copying.
    var raw: String

    /// CSV representation of headers and rows, preserving inline Markdown.
    var csv: String {
        ([headers] + rows)
            .map { $0.map(Self.csvField).joined(separator: ",") }
            .joined(separator: "\n")
    }

    /// Replaces HTML `<br>` / `<br/>` / `<br />` tags (common inside LLM tables) with newlines.
    static func normalizeLineBreaks(_ cell: String) -> String {
        guard cell.contains("<") else { return cell }
        return cell.replacingOccurrences(
            of: #"(?i)<br\s*/?>"#,
            with: "\n",
            options: .regularExpression
        )
    }

    private static func csvField(_ value: String) -> String {
        let cleaned = normalizeLineBreaks(value)
        if cleaned.contains(",") || cleaned.contains("\"") || cleaned.contains("\n") || cleaned.contains("\r") {
            return "\"" + cleaned.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return cleaned
    }
}

/// A message body split into prose, fenced code blocks, and Markdown tables.
enum Segment: Equatable {
    case prose(String)
    /// A fenced block. `info` is the fence's label, e.g. "subject", "shell".
    case code(info: String, text: String)
    /// A GFM pipe table.
    case table(MarkdownTable)

    static func parse(_ text: String) -> [Segment] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var out: [Segment] = []
        var prose: [String] = []
        var code: (char: Character, length: Int, info: String, lines: [String])?
        var activeHTML: HTMLBlockKind?
        var inParagraph = false

        func flushProse() {
            let p = prose.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !p.isEmpty { out.append(.prose(p)) }
            prose = []
            inParagraph = false
        }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 1. Inside a fenced code block: only a matching closing fence ends it.
            if var c = code {
                if let fence = parseFence(line: line, trimmed: trimmed),
                   fence.char == c.char && fence.length >= c.length && fence.info.isEmpty {
                    out.append(.code(info: c.info, text: c.lines.joined(separator: "\n")))
                    code = nil
                } else {
                    c.lines.append(line)
                    code = c
                }
                i += 1
                continue
            }

            // Chat replies often place fenced examples immediately after HTML tags.
            // Keep those examples readable even when the tag is not closed.
            if let html = activeHTML, html.allowsFencedExamples,
               let fence = parseFence(line: line, trimmed: trimmed) {
                activeHTML = nil
                flushProse()
                code = (fence.char, fence.length, fence.info, [])
                i += 1
                continue
            }

            // 2. Inside an active HTML block: tables are ignored until its close.
            if let html = activeHTML {
                prose.append(line)
                if html.ends(on: line, trimmed: trimmed) {
                    activeHTML = nil
                    inParagraph = false
                }
                i += 1
                continue
            }

            // 3. Opening fenced code block (backticks or tildes).
            if let fence = parseFence(line: line, trimmed: trimmed) {
                flushProse()
                code = (fence.char, fence.length, fence.info, [])
                i += 1
                continue
            }

            // 4. Opening HTML block (CommonMark §4.6 types 1-6 always; type 7 only when not interrupting a paragraph).
            if !isIndentedCode(line), let html = htmlBlockStart(trimmed, allowType7: !inParagraph) {
                prose.append(line)
                if html.ends(on: line, trimmed: trimmed) {
                    inParagraph = false
                } else {
                    activeHTML = html
                    inParagraph = false
                }
                i += 1
                continue
            }

            // 5. GFM Markdown pipe table.
            if i + 1 < lines.count,
               let parsed = parseHeaderAndDelimiter(headerLine: line, delimiterLine: lines[i + 1]) {
                flushProse()
                var rows: [[String]] = []
                var j = i + 2
                let columnCount = parsed.headers.count
                while j < lines.count {
                    let rawLine = lines[j]
                    let rowTrimmed = rawLine.trimmingCharacters(in: .whitespaces)
                    if rowTrimmed.isEmpty || isBlockBoundary(rowTrimmed) || parseFence(line: rawLine, trimmed: rowTrimmed) != nil {
                        break
                    }
                    guard let row = splitTableRow(rawLine, allowSingleCell: true) else { break }
                    var cells = row.cells
                    if cells.count < columnCount {
                        cells.append(contentsOf: repeatElement("", count: columnCount - cells.count))
                    } else if cells.count > columnCount {
                        cells = Array(cells.prefix(columnCount))
                    }
                    rows.append(cells)
                    j += 1
                }
                let raw = lines[i..<j].joined(separator: "\n")
                out.append(.table(MarkdownTable(
                    headers: parsed.headers,
                    alignments: parsed.alignments,
                    rows: rows,
                    raw: raw
                )))
                inParagraph = false
                i = j
                continue
            }

            // 6. Ordinary prose line.
            prose.append(line)
            if trimmed.isEmpty || isBlockBoundary(trimmed) {
                inParagraph = false
            } else {
                inParagraph = true
            }
            i += 1
        }

        if let c = code {
            out.append(.code(info: c.info, text: c.lines.joined(separator: "\n"))) // unclosed while streaming
        }
        flushProse()
        return out
    }

    /// Returns the `index`-th Markdown table parsed from `text`, or `nil` if out of bounds.
    /// Used by the full-screen table viewer so it stays synchronized while a message streams.
    static func table(at index: Int, in text: String) -> MarkdownTable? {
        guard index >= 0 else { return nil }
        var seen = 0
        for seg in parse(text) {
            if case .table(let table) = seg {
                if seen == index { return table }
                seen += 1
            }
        }
        return nil
    }

    private static func parseFence(line: String, trimmed: String) -> (char: Character, length: Int, info: String)? {
        guard let first = trimmed.first, first == "`" || first == "~" else {
            return nil
        }
        var length = 0
        for ch in trimmed {
            if ch == first {
                length += 1
            } else {
                break
            }
        }
        guard length >= 3 else { return nil }
        let rest = String(trimmed.dropFirst(length)).trimmingCharacters(in: .whitespaces)
        // Per CommonMark §4.5, backtick fence info strings cannot contain backticks.
        if first == "`" && rest.contains("`") { return nil }
        return (first, length, rest)
    }

    private static func parseHeaderAndDelimiter(
        headerLine: String,
        delimiterLine: String
    ) -> (headers: [String], alignments: [TableAlignment])? {
        guard !isIndentedCode(headerLine), !isIndentedCode(delimiterLine) else {
            return nil
        }
        guard let delimiter = splitTableRow(delimiterLine),
              !delimiter.cells.isEmpty else {
            return nil
        }
        let trimmedHeader = headerLine.trimmingCharacters(in: .whitespaces)
        guard !trimmedHeader.isEmpty, !isBlockBoundary(trimmedHeader) else {
            return nil
        }
        let allowSingleCellHeader = delimiter.cells.count == 1 && delimiter.hasOuterPipes
        guard let header = splitTableRow(headerLine, allowSingleCell: allowSingleCellHeader),
              header.cells.count == delimiter.cells.count else {
            return nil
        }
        let hasOuterPipes = header.hasOuterPipes || delimiter.hasOuterPipes
        if !hasOuterPipes && header.cells.count < 2 {
            return nil
        }
        var alignments: [TableAlignment] = []
        alignments.reserveCapacity(delimiter.cells.count)
        for cell in delimiter.cells {
            guard let alignment = parseDelimiterCell(cell) else {
                return nil
            }
            alignments.append(alignment)
        }
        return (header.cells, alignments)
    }

    private static func parseDelimiterCell(_ cell: String) -> TableAlignment? {
        let trimmed = cell.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let startsColon = trimmed.hasPrefix(":")
        let endsColon = trimmed.hasSuffix(":")
        var core = trimmed[...]
        if startsColon { core = core.dropFirst() }
        if endsColon && !core.isEmpty { core = core.dropLast() }
        guard !core.isEmpty, core.allSatisfy({ $0 == "-" }) else {
            return nil
        }
        if startsColon && endsColon { return .center }
        if endsColon { return .trailing }
        return .leading
    }

    /// Splits a single GFM table row on unescaped `|` characters (GFM §4.10).
    /// Escaped pipes (`\|`, or any odd run of backslashes before `|`) stay inside the cell;
    /// even backslash runs pair up and leave `|` as a column delimiter.
    /// When `allowSingleCell` is true (body rows), a non-empty line with no unescaped pipes
    /// becomes a single-cell row instead of terminating the table.
    private static func splitTableRow(_ line: String, allowSingleCell: Bool = false) -> (cells: [String], hasOuterPipes: Bool)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        let chars = Array(trimmed)
        var rawParts: [String] = []
        var current = ""
        var pipeCount = 0
        var leadingPipe = false
        var trailingPipe = false

        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "\\" {
                var run = 0
                while i + run < chars.count && chars[i + run] == "\\" {
                    run += 1
                }
                if i + run < chars.count && chars[i + run] == "|" {
                    if run % 2 == 1 {
                        // Odd backslash run: final backslash escapes the pipe.
                        current.append(String(repeating: "\\", count: run - 1))
                        current.append("|")
                        i += run + 1
                    } else {
                        // Even backslash run: backslashes pair up; pipe stays a delimiter.
                        current.append(String(repeating: "\\", count: run))
                        i += run
                    }
                    continue
                }
                current.append(String(repeating: "\\", count: run))
                i += run
                continue
            }
            if ch == "|" {
                pipeCount += 1
                if i == 0 { leadingPipe = true }
                if i == chars.count - 1 && i > 0 { trailingPipe = true }
                rawParts.append(current)
                current = ""
                i += 1
                continue
            }
            current.append(ch)
            i += 1
        }
        if pipeCount == 0 {
            guard allowSingleCell else { return nil }
            return ([current.trimmingCharacters(in: .whitespaces)], false)
        }
        rawParts.append(current)

        var slice = rawParts[...]
        if leadingPipe { slice = slice.dropFirst() }
        if trailingPipe { slice = slice.dropLast() }
        let cells = slice.map { $0.trimmingCharacters(in: .whitespaces) }
        guard !cells.isEmpty else { return nil }
        return (cells, leadingPipe || trailingPipe)
    }

    private static func isIndentedCode(_ line: String) -> Bool {
        var columns = 0
        for ch in line {
            if ch == " " {
                columns += 1
            } else if ch == "\t" {
                columns += 4 - (columns % 4)
            } else {
                break
            }
            if columns >= 4 { return true }
        }
        return false
    }

    /// CommonMark §4.6 block-level HTML tag names (types 1 & 6) that interrupt paragraphs and tables.
    private static let htmlBlockTags: Set<String> = [
        "address", "article", "aside", "base", "basefont", "blockquote", "body",
        "caption", "center", "col", "colgroup", "dd", "details", "dialog", "dir",
        "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form",
        "frame", "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head", "header",
        "hr", "html", "iframe", "legend", "li", "link", "main", "menu", "menuitem",
        "nav", "noframes", "ol", "optgroup", "option", "p", "param", "pre",
        "script", "search", "section", "style", "summary", "table", "tbody", "td",
        "textarea", "tfoot", "th", "thead", "title", "tr", "track", "ul",
    ]

    private static let htmlRawBlockTags: Set<String> = ["pre", "script", "style", "textarea"]

    private enum HTMLBlockKind {
        case comment
        case processingInstruction
        case declaration
        case cdata
        case rawTag(String)
        case blockTag

        var allowsFencedExamples: Bool {
            switch self {
            case .rawTag, .blockTag: true
            default: false
            }
        }

        func ends(on line: String, trimmed: String) -> Bool {
            switch self {
            case .comment:
                return line.contains("-->")
            case .processingInstruction:
                return line.contains("?>")
            case .declaration:
                return line.contains(">")
            case .cdata:
                return line.contains("]]>")
            case .rawTag(let tag):
                return line.lowercased().contains("</\(tag)>")
            case .blockTag:
                return trimmed.isEmpty
            }
        }
    }

    private static func htmlBlockStart(_ trimmed: String, allowType7: Bool) -> HTMLBlockKind? {
        guard trimmed.hasPrefix("<") else { return nil }
        if trimmed.hasPrefix("<!--") { return .comment }
        if trimmed.hasPrefix("<?") { return .processingInstruction }
        if trimmed.hasPrefix("<![CDATA[") { return .cdata }
        if trimmed.hasPrefix("<!"), let third = trimmed.dropFirst(2).first, third.isASCII && third.isLetter {
            return .declaration
        }
        var rest = trimmed.dropFirst()
        let isClosing = rest.first == "/"
        if isClosing { rest = rest.dropFirst() }
        var tag = ""
        while let ch = rest.first, ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-") {
            if tag.isEmpty && !ch.isLetter { return nil }
            tag.append(ch.lowercased())
            rest = rest.dropFirst()
        }
        guard !tag.isEmpty else { return nil }
        let boundaryOK: Bool
        if let next = rest.first {
            boundaryOK = next == " " || next == "\t" || next == ">" || rest.hasPrefix("/>")
        } else {
            boundaryOK = true
        }
        if boundaryOK {
            if !isClosing && htmlRawBlockTags.contains(tag) {
                return .rawTag(tag)
            }
            if htmlBlockTags.contains(tag) {
                return .blockTag
            }
        }
        // CommonMark §4.6 type 7: a complete opening or closing tag on its own line
        // starts an HTML block only when not interrupting a paragraph.
        if allowType7 && isStandaloneCompleteHTMLTag(trimmed) {
            return .blockTag
        }
        return nil
    }

    /// Matches a complete CommonMark §4.6 type 7 opening (`<tag ...>`) or closing (`</tag>`)
    /// HTML tag occupying the entire trimmed line.
    private static func isStandaloneCompleteHTMLTag(_ trimmed: String) -> Bool {
        let closingPattern = #"^</[A-Za-z][A-Za-z0-9-]*[ \t]*>$"#
        if trimmed.range(of: closingPattern, options: .regularExpression) != nil {
            return true
        }
        let openPattern = #"^<[A-Za-z][A-Za-z0-9-]*(?:[ \t]+[A-Za-z_:][A-Za-z0-9_.:-]*(?:[ \t]*=[ \t]*(?:[^ \t"'=<>`]+|'[^']*'|"[^"]*"))?)*[ \t]*/?>$"#
        return trimmed.range(of: openPattern, options: .regularExpression) != nil
    }

    private static func isBlockBoundary(_ trimmed: String) -> Bool {
        if trimmed.hasPrefix(">") || trimmed.hasPrefix("~~~") || htmlBlockStart(trimmed, allowType7: false) != nil {
            return true
        }
        if trimmed == "-" || trimmed == "*" || trimmed == "+" ||
            trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") ||
            trimmed.hasPrefix("-\t") || trimmed.hasPrefix("*\t") || trimmed.hasPrefix("+\t") {
            return true
        }
        // Thematic breaks (---, ***, ___ with optional spaces).
        let noSpaces = trimmed.filter { $0 != " " && $0 != "\t" }
        if noSpaces.count >= 3, let first = noSpaces.first,
           (first == "-" || first == "*" || first == "_"),
           noSpaces.allSatisfy({ $0 == first }) {
            return true
        }
        // Ordered list items (e.g. "1.", "1. item", or "1) item").
        var digits = 0
        for ch in trimmed {
            if ch.isNumber {
                digits += 1
            } else {
                if digits >= 1 && (ch == "." || ch == ")") {
                    let rest = trimmed.dropFirst(digits + 1)
                    if rest.isEmpty || rest.first == " " || rest.first == "\t" { return true }
                }
                break
            }
        }
        // ATX headings (# through ######, including empty headings like "#") terminate a table.
        var hashes = 0
        for ch in trimmed {
            if ch == "#" {
                hashes += 1
            } else {
                return hashes >= 1 && hashes <= 6 && (ch == " " || ch == "\t")
            }
        }
        return hashes >= 1 && hashes <= 6
    }
}
