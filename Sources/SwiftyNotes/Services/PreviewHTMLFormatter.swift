import Foundation
import Markdown

/// Writes a parsed note as the HTML that ``HTMLSubsetParser`` reads.
///
/// It differs from swift-markdown's `HTMLFormatter` in what the preview needs:
/// text and attribute values are escaped one code point at a time, quotes
/// included, so any address or title comes back whole; an image carries its
/// alternative text; and a list item carries what the tree knows about its
/// spacing and number (see ``Attribute``).
struct PreviewHTMLFormatter: MarkupWalker {
    enum Attribute {
        /// On an `<li>` that a blank line separates from the item before it:
        /// only those are pushed apart, so tight runs stay together.
        static let loose = "data-loose"
        /// On an ordered `<li>` after a blank line: the number the author
        /// typed. CommonMark merges `1. a\n2. b\n\n1. c` into one list numbered
        /// 1, 2, 3, but the `1.` after the blank line starts a new group.
        static let restart = "data-restart"
    }

    private(set) var result = ""

    private let lines: [Substring.UTF8View]
    /// How many blank lines precede each line, those in code blocks aside.
    private let blankLinesBefore: [Int]
    /// The line of the item before the next one, if nothing but lists came in
    /// between: a list right after another list (`* b` after `- a`) is spaced
    /// like more of the same.
    private var previousItemLine: Int?
    private var tableAlignments: [Table.ColumnAlignment?] = []
    private var tableColumn = 0
    private var inTableHead = false

    /// `source` is the text `document` was parsed from.
    static func format(_ document: Document, source: String) -> String {
        var formatter = PreviewHTMLFormatter(document: document, source: source)
        formatter.visit(document)
        return formatter.result
    }

    private init(document: Document, source: String) {
        lines = source.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { Substring($0).utf8 }
        var code = CodeBlockLines()
        code.visit(document)
        var insideCode = Array(repeating: false, count: lines.count)
        for range in code.ranges {
            for line in range.clamped(to: 0 ..< lines.count) { insideCode[line] = true }
        }
        var count = 0
        var counts: [Int] = []
        counts.reserveCapacity(lines.count + 1)
        for (index, line) in lines.enumerated() {
            counts.append(count)
            if !insideCode[index], line.allSatisfy({ $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t") || $0 == UInt8(ascii: ">") }) {
                count += 1
            }
        }
        counts.append(count)
        blankLinesBefore = counts
    }

    private mutating func element(_ tag: String, _ content: any Markup, lineBreak: String = "") {
        result += "<\(tag)>"
        descendInto(content)
        result += "</\(tag)>\(lineBreak)"
    }

    // MARK: - Blocks

    mutating func visitBlockQuote(_ blockQuote: BlockQuote) {
        previousItemLine = nil
        element("blockquote", blockQuote, lineBreak: "\n")
        previousItemLine = nil
    }

    mutating func visitCodeBlock(_ codeBlock: CodeBlock) {
        let language = codeBlock.language.map { " class=\"language-\(escaped($0))\"" } ?? ""
        result += "<pre><code\(language)>\(escaped(codeBlock.code))</code></pre>\n"
        previousItemLine = nil
    }

    mutating func visitHeading(_ heading: Markdown.Heading) {
        element("h\(heading.level)", heading, lineBreak: "\n")
        previousItemLine = nil
    }

    mutating func visitThematicBreak(_: ThematicBreak) {
        result += "<hr />\n"
        previousItemLine = nil
    }

    mutating func visitHTMLBlock(_ html: HTMLBlock) {
        result += html.rawHTML
        previousItemLine = nil
    }

    mutating func visitParagraph(_ paragraph: Paragraph) {
        element("p", paragraph, lineBreak: "\n")
        previousItemLine = nil
    }

    mutating func visitUnorderedList(_ list: UnorderedList) {
        element("ul", list, lineBreak: "\n")
    }

    mutating func visitOrderedList(_ list: OrderedList) {
        result += list.startIndex == 1 ? "<ol>" : "<ol start=\"\(list.startIndex)\">"
        descendInto(list)
        result += "</ol>\n"
    }

    mutating func visitListItem(_ item: Markdown.ListItem) {
        result += "<li"
        let line = item.range.map { $0.lowerBound.line - 1 }
        if let line, let previous = previousItemLine, blankLines(between: previous, and: line) > 0 {
            result += " \(Attribute.loose)=\"\""
            if item.indexInParent > 0, item.parent is OrderedList, let number = typedNumber(of: item) {
                result += " \(Attribute.restart)=\"\(number)\""
            }
        }
        result += ">"
        if let checkbox = item.checkbox {
            result += "<input type=\"checkbox\"\(checkbox == .checked ? " checked=\"\"" : "") /> "
        }
        previousItemLine = nil
        descendInto(item)
        previousItemLine = line
        result += "</li>\n"
    }

    private func blankLines(between first: Int, and second: Int) -> Int {
        guard blankLinesBefore.indices.contains(first), blankLinesBefore.indices.contains(second) else { return 0 }
        return blankLinesBefore[second] - blankLinesBefore[first]
    }

    /// The number in front of an ordered item as the author typed it.
    private func typedNumber(of item: Markdown.ListItem) -> Int? {
        guard let start = item.range?.lowerBound, lines.indices.contains(start.line - 1) else { return nil }
        let digits = lines[start.line - 1].dropFirst(start.column - 1)
            .prefix { (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0) }
        return digits.count <= 9 ? Int(String(decoding: digits, as: UTF8.self)) : nil
    }

    // MARK: - Tables

    mutating func visitTable(_ table: Table) {
        tableAlignments = table.columnAlignments
        element("table", table, lineBreak: "\n")
        previousItemLine = nil
    }

    mutating func visitTableHead(_ head: Table.Head) {
        inTableHead = true
        tableColumn = 0
        result += "<thead>"
        element("tr", head)
        result += "</thead>\n"
        inTableHead = false
    }

    mutating func visitTableBody(_ body: Table.Body) {
        guard !body.isEmpty else { return }
        element("tbody", body, lineBreak: "\n")
    }

    mutating func visitTableRow(_ row: Table.Row) {
        tableColumn = 0
        element("tr", row, lineBreak: "\n")
    }

    mutating func visitTableCell(_ cell: Table.Cell) {
        guard tableAlignments.indices.contains(tableColumn) else { return }
        let alignment = tableAlignments[tableColumn]
        tableColumn += 1
        guard cell.colspan > 0, cell.rowspan > 0 else { return }
        let tag = inTableHead ? "th" : "td"
        result += "<\(tag)"
        if let alignment { result += " align=\"\(alignment)\"" }
        result += ">"
        descendInto(cell)
        result += "</\(tag)>"
    }

    // MARK: - Inline

    mutating func visitText(_ text: Text) {
        result += escaped(text.string)
    }

    mutating func visitInlineCode(_ inlineCode: InlineCode) {
        result += "<code>\(escaped(inlineCode.code))</code>"
    }

    mutating func visitSymbolLink(_ symbolLink: SymbolLink) {
        guard let destination = symbolLink.destination else { return }
        result += "<code>\(escaped(destination))</code>"
    }

    mutating func visitEmphasis(_ emphasis: Emphasis) {
        element("em", emphasis)
    }

    mutating func visitStrong(_ strong: Strong) {
        element("strong", strong)
    }

    mutating func visitStrikethrough(_ strikethrough: Strikethrough) {
        element("del", strikethrough)
    }

    mutating func visitImage(_ image: Markdown.Image) {
        result += "<img"
        if let source = image.source, !source.isEmpty { result += " src=\"\(escaped(source))\"" }
        if let title = image.title, !title.isEmpty { result += " title=\"\(escaped(title))\"" }
        let alt = image.plainText
        if !alt.isEmpty { result += " alt=\"\(escaped(alt))\"" }
        result += " />"
    }

    mutating func visitLink(_ link: Markdown.Link) {
        result += link.destination.map { "<a href=\"\(escaped($0))\">" } ?? "<a>"
        descendInto(link)
        result += "</a>"
    }

    mutating func visitInlineHTML(_ inlineHTML: InlineHTML) {
        result += inlineHTML.rawHTML
    }

    mutating func visitInlineAttributes(_ attributes: InlineAttributes) {
        element("span", attributes)
    }

    mutating func visitLineBreak(_: LineBreak) {
        result += "<br />\n"
    }

    mutating func visitSoftBreak(_: SoftBreak) {
        result += "\n"
    }

    /// The same escapes as Pango markup; ``decodingHTMLEntities(_:)`` undoes them.
    private func escaped(_ text: String) -> String {
        pangoEscapeAttribute(text)
    }
}

/// The 0-based lines of every code block.
private struct CodeBlockLines: MarkupWalker {
    var ranges: [Range<Int>] = []

    mutating func visitCodeBlock(_ codeBlock: CodeBlock) {
        guard let range = codeBlock.range, range.lowerBound.line <= range.upperBound.line else { return }
        ranges.append(range.lowerBound.line - 1 ..< range.upperBound.line)
    }
}
