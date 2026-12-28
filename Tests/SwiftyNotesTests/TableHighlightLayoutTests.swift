#if !os(macOS)
import Foundation
@testable import SwiftyNotes
import Testing

/// Pure-logic tests for ``MarkdownPreview/tableCellGeometries(headers:rows:)``
/// and ``MarkdownPreview/tableColumnMinChars(headers:rows:)`` — the per-cell
/// searchable-offset mapping and minimum column-width floor used by the
/// native `GtkGrid` table renderer. No GTK, no window, no render.
@MainActor
struct TableHighlightLayoutTests {
    @Test("Header and body cells map to row-major grid indices") func headerAndBodyCellsMapToRowMajorGridIndices() {
        let cells = MarkdownPreview.tableCellGeometries(
            headers: [.plain("Area"), .plain("Note")],
            rows: [[.plain("A1"), .plain("B1")]],
        )
        #expect(cells.map(\.cellIndex) == [0, 1, 2, 3])
    }

    @Test("Ragged row with fewer cells than headers still maps its cells") func raggedRowWithFewerCellsThanHeadersStillMapsItsCells() {
        let cells = MarkdownPreview.tableCellGeometries(
            headers: [.plain("Col1"), .plain("Col2"), .plain("Col3")],
            rows: [
                [.plain("only")], // 1 cell in a 3-column table (gridRow 1, col 0 → index 3)
                [.plain("r2c1"), .plain("r2c2")], // gridRow 2, cols 0..1 → indices 6, 7
            ],
        )
        #expect(cells.count == 6)
        #expect(cells.map(\.cellIndex) == [0, 1, 2, 3, 6, 7])
    }

    @Test("Over-long row's extra cell is searchable but has no grid cell") func overLongRowsExtraCellIsSearchableButHasNoGridCell() {
        let cells = MarkdownPreview.tableCellGeometries(
            headers: [.plain("A"), .plain("B")],
            rows: [[.plain("x"), .plain("y"), .plain("z")]], // 3 cells, 2 columns
        )
        #expect(cells.count == 5)
        #expect(cells[4].cellIndex == nil)
        #expect(cells[4].searchableOffset > cells[3].searchableOffset)
    }

    @Test("Empty cell is zero-length and the following cell still maps") func emptyCellIsZeroLengthAndTheFollowingCellStillMaps() {
        let cells = MarkdownPreview.tableCellGeometries(
            headers: [.plain("H1"), .plain("H2")],
            rows: [[.plain(""), .plain("val")]],
        )
        #expect(cells[2].length == 0)
        #expect(cells[2].cellIndex == 2)
        #expect(cells[3].cellIndex == 3)
        #expect(cells[3].length == 3)
    }

    @Test("Header-only table maps header cells and has no body entries") func headerOnlyTableMapsHeaderCellsAndHasNoBodyEntries() {
        let cells = MarkdownPreview.tableCellGeometries(
            headers: [.plain("Only"), .plain("Headers")],
            rows: [],
        )
        #expect(cells.count == 2)
        #expect(cells.map(\.cellIndex) == [0, 1])
    }

    @Test("Emoji cell content counts characters not UTF-8 bytes") func emojiCellContentCountsCharactersNotBytes() {
        let cells = MarkdownPreview.tableCellGeometries(
            headers: [.plain("Mood"), .plain("Icon")],
            rows: [[.plain("happy"), .plain("😀")]],
        )
        #expect(cells[3].length == 1)
        #expect(cells[3].cellIndex == 3)
    }

    @Test("Searchable offsets match the engine cell ordering") func searchableOffsetsMatchTheEngineCellOrdering() {
        let headers: [RenderedText] = [.plain("Area"), .plain("Note")]
        let rows: [[RenderedText]] = [[.plain("A1"), .plain("B1")]]
        let cells = MarkdownPreview.tableCellGeometries(headers: headers, rows: rows)

        let flat = (["Area\nNote"] + ["A1", "B1"]).joined(separator: "\n")
        let expectedCellText = ["Area", "Note", "A1", "B1"]
        for (index, cell) in cells.enumerated() {
            let start = flat.index(flat.startIndex, offsetBy: cell.searchableOffset)
            let end = flat.index(start, offsetBy: cell.length)
            #expect(String(flat[start ..< end]) == expectedCellText[index])
        }
        #expect(cells.map(\.searchableOffset) == [0, 5, 10, 13])
    }

    @Test("Column minimum widths keep short columns compact and clamp long prose columns") func columnMinCharsKeepShortCompactAndClampLong() {
        let widths = MarkdownPreview.tableColumnMinChars(
            headers: [.plain("ID"), .plain("Status"), .plain("Description"), .plain("")],
            rows: [[
                .plain("42"),
                .plain("Active"),
                .plain("A very long prose description that should wrap instead of stretching the table"),
                .plain(""),
            ]],
        )
        #expect(widths == [2, 6, MarkdownPreview.tableColumnReadableMinChars, 1])
    }

    @Test("A copied table is tab-separated, with the columns the preview shows") func copiedTableIsTabSeparated() {
        let text = MarkdownPreview.tableClipboardText(
            headers: [.plain("A"), .plain("B")],
            rows: [
                [RenderedText(markup: "<b>x</b> &amp; y", plainText: "x & y"), .plain("two\nlines\tand a tab")],
                [.plain("short")],
                [.plain("1"), .plain("2"), .plain("not shown")],
            ],
        )
        #expect(text == "A\tB\nx & y\ttwo lines and a tab\nshort\t\n1\t2")
    }
}
#endif
