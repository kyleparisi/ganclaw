import XCTest

final class MarkdownTableTests: XCTestCase {
    func testParsesGFMTableWithCRLFAndAlignments() {
        let text = "Intro\r\n| Metric | Plan | Actual |\r\n| --- | :---: | ---: |\r\n| Latency | 50ms | 42ms |\r\n| Errors | 0 | 1 |"
        let segments = Segment.parse(text)
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0], .prose("Intro"))
        guard case .table(let table) = segments[1] else {
            return XCTFail("expected table")
        }
        XCTAssertEqual(table.headers, ["Metric", "Plan", "Actual"])
        XCTAssertEqual(table.alignments, [.leading, .center, .trailing])
        XCTAssertEqual(table.rows, [
            ["Latency", "50ms", "42ms"],
            ["Errors", "0", "1"],
        ])
    }

    func testNormalizesHTMLBreaksAndExportsCSV() {
        let table = MarkdownTable(
            headers: ["Service", "Notes"],
            alignments: [.leading, .leading],
            rows: [["API, v2", "Line 1<BR />Line 2"]],
            raw: "| Service | Notes |"
        )
        XCTAssertEqual(MarkdownTable.normalizeLineBreaks("Line 1<br>Line 2<BR/>Line 3"), "Line 1\nLine 2\nLine 3")
        XCTAssertEqual(table.csv, "Service,Notes\n\"API, v2\",\"Line 1\nLine 2\"")
    }

    func testBackslashEscapesAndSingleCellBodyRows() {
        let text = """
        | Key \\\\| Value \\| Info |
        | --- | --- |
        SoloRow
        | k \\\\| v \\| 2 |
        """
        let segments = Segment.parse(text)
        XCTAssertEqual(segments.count, 1)
        guard case .table(let table) = segments[0] else {
            return XCTFail("expected table")
        }
        XCTAssertEqual(table.headers, ["Key \\\\", "Value | Info"])
        XCTAssertEqual(table.rows, [
            ["SoloRow", ""],
            ["k \\\\", "v | 2"],
        ])
        XCTAssertEqual(Segment.table(at: 0, in: text), table)
        XCTAssertNil(Segment.table(at: 1, in: text))
    }

    func testUnmatchedAndEscapedBackticksKeepColumnBoundaries() {
        let text = """
        | `Draft | \\`Escaped |
        | --- | --- |
        | `open | closed |
        | \\`a | `b \\| c\\` |
        """
        guard case .table(let table)? = Segment.parse(text).first else {
            return XCTFail("expected table")
        }
        XCTAssertEqual(table.headers, ["`Draft", "\\`Escaped"])
        XCTAssertEqual(table.rows, [
            ["`open", "closed"],
            ["\\`a", "`b | c\\`"],
        ])
    }

    func testSingleColumnPipeFreeHeaderWithPipedDelimiter() {
        let text = "Name\n| :---: |\nAlice"
        guard case .table(let table)? = Segment.parse(text).first else {
            return XCTFail("expected single-column table")
        }
        XCTAssertEqual(table.headers, ["Name"])
        XCTAssertEqual(table.alignments, [.center])
        XCTAssertEqual(table.rows, [["Alice"]])

        guard case .table(let shortOne)? = Segment.parse("| Name |\n| - |\n| Alice |").first else {
            return XCTFail("expected 1-dash single-column table")
        }
        XCTAssertEqual(shortOne.rows, [["Alice"]])
        guard case .table(let shortTwo)? = Segment.parse("| Name |\n| -- |\n| Bob |").first else {
            return XCTFail("expected 2-dash single-column table")
        }
        XCTAssertEqual(shortTwo.rows, [["Bob"]])
    }

    func testIndentedCodeAndEmptyBlockMarkersAreNotTables() {
        let indented = "    | A | B |\n    | --- | --- |\n    | 1 | 2 |"
        XCTAssertEqual(Segment.parse(indented), [.prose("| A | B |\n    | --- | --- |\n    | 1 | 2 |")])
        XCTAssertEqual(Segment.parse("#\n| --- |\nAlice"), [.prose("#\n| --- |\nAlice")])
        XCTAssertEqual(Segment.parse("1.\n| --- |\nAlice"), [.prose("1.\n| --- |\nAlice")])
        XCTAssertEqual(Segment.parse("<div>\n| --- |\nAlice"), [.prose("<div>\n| --- |\nAlice")])
        let htmlAfter = "| A | B |\n| --- | --- |\n| 1 | 2 |\n<details>\nmore\n</details>"
        let segs = Segment.parse(htmlAfter)
        XCTAssertEqual(segs.count, 2)
        XCTAssertEqual(segs[1], .prose("<details>\nmore\n</details>"))

        // Tables inside tilde fences and HTML blocks stay non-table segments.
        XCTAssertEqual(
            Segment.parse("~~~\n| A | B |\n| --- | --- |\n| 1 | 2 |\n~~~"),
            [.code(info: "", text: "| A | B |\n| --- | --- |\n| 1 | 2 |")]
        )
        let divTable = "<div>\n| A | B |\n| --- | --- |\n| 1 | 2 |\n</div>"
        XCTAssertEqual(Segment.parse(divTable), [.prose(divTable)])
        let commentFence = "<!--\n~~~\n| A | B |\n~~~\n| C | D |\n| --- | --- |\n-->"
        XCTAssertEqual(Segment.parse(commentFence), [.prose(commentFence)])
        let customTag = "<custom>\n| A | B |\n| --- | --- |\n| 1 | 2 |\n</custom>"
        XCTAssertEqual(Segment.parse(customTag), [.prose(customTag)])
    }
}
