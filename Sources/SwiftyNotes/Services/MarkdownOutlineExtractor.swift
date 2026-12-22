import Foundation
import Markdown

/// Flattens a Markdown document into a list of ``Heading`` rows ordered
/// by source position. Pairs `[RenderedBlock]` (already produced by the
/// preview renderer) with the source markdown to populate both
/// `blockIndex` and `line` on each heading.
///
/// The renderer is the authority on what's a heading (it has already
/// applied trimming / empty-block dropping), so we walk the blocks for
/// `(level, text, blockIndex)` tuples and use swift-markdown only to
/// supply line numbers. The source walk mirrors what becomes a heading
/// block — a heading inside a blockquote does not (the quote renders as
/// one block), an `<h1>`…`<h6>` in raw HTML does — and each rendered
/// heading is then paired with a source heading of the same level, by
/// text where the texts agree, in document order. A rendered heading no
/// source heading can be paired with is left out rather than handed a
/// neighbour's line: a wrong line sends a jump, a fold or a section move
/// to somebody else's text.
enum MarkdownOutlineExtractor {
    static func extract(markdown: String, blocks: [RenderedBlock]) -> [Heading] {
        extract(extraction: MathSpanExtractor.extract(from: markdown), blocks: blocks)
    }

    /// The same, from the math extraction of the markdown, for a caller that
    /// already has one (the renderer takes it too).
    static func extract(extraction: MathSpanExtractor.Extraction, blocks: [RenderedBlock]) -> [Heading] {
        let blockHeadings = blocks.enumerated().compactMap { idx, block -> (Int, String, Int)? in
            guard case let .heading(level, text) = block else { return nil }
            return (level, text.plainText, idx)
        }
        guard !blockHeadings.isEmpty else { return [] }

        let sources = sourceHeadings(in: extraction)

        var occurrences: [String: Int] = [:]
        var result: [Heading] = []
        result.reserveCapacity(min(blockHeadings.count, sources.count))
        // Usually nothing was dropped on the way to the preview and the two
        // lists are the same headings, however their texts are spelled.
        let correspond = blockHeadings.count == sources.count
            && zip(blockHeadings, sources).allSatisfy { $0.0 == $1.level }
        var index = SourceIndex(sources)
        var cursor = 0
        for (level, text, blockIndex) in blockHeadings {
            // Slug every rendered heading, paired or not, so the ids of the
            // rows that stay do not depend on whether a neighbour was placed.
            let id = HeadingSlug.slug(text, occurrences: &occurrences)
            guard let match = correspond
                ? cursor
                : index.next(level: level, text: text, from: cursor)
            else { continue }
            cursor = match + 1
            result.append(Heading(
                id: id,
                level: level,
                text: text,
                blockIndex: blockIndex,
                line: sources[match].line,
            ))
        }
        return result
    }

    /// 1-based lines that hold a heading the outline can show, for a check
    /// that a row's line still is one before the text is rewritten.
    static func headingLines(in markdown: String) -> Set<Int> {
        Set(sourceHeadings(in: MathSpanExtractor.extract(from: markdown)).map(\.line))
    }

    private struct SourceHeading {
        let level: Int
        let text: String
        let line: Int
    }

    private struct SourceIndex {
        private struct Key: Hashable {
            let level: Int
            let text: String
        }

        private let sources: [SourceHeading]
        /// Positions in `sources`, last first; the ones passed are dropped.
        private var positions: [Key: [Int]] = [:]

        init(_ sources: [SourceHeading]) {
            self.sources = sources
            for (position, source) in sources.enumerated().reversed() {
                positions[Key(level: source.level, text: normalized(source.text)), default: []].append(position)
            }
        }

        /// The first source heading from `cursor` on with the same level and
        /// text; failing that, the one at `cursor` if its level matches (the
        /// texts can legitimately differ: emoji shortcodes, math, entities).
        mutating func next(level: Int, text: String, from cursor: Int) -> Int? {
            guard cursor < sources.count else { return nil }
            let key = Key(level: level, text: normalized(text))
            while let position = positions[key]?.last {
                if position >= cursor { return position }
                positions[key]?.removeLast()
            }
            return sources[cursor].level == level ? cursor : nil
        }
    }

    private static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Headings in document order with their 1-based source line, via
    /// swift-markdown. Falls back to line `1` if the parser didn't attach a
    /// range (defensive — every CommonMark heading has one in practice).
    private static func sourceHeadings(in extraction: MathSpanExtractor.Extraction) -> [SourceHeading] {
        // Parse the source with its math cut out (line numbers unchanged), as
        // the renderer does: a `#` line or setext underline inside `$$…$$` is
        // TeX, not a heading.
        guard let document = MarkdownDocumentParser.document(parsing: extraction.markdown) else { return [] }
        var headings: [SourceHeading] = []
        for child in document.children {
            collectHeadings(from: child, into: &headings)
        }
        return headings
    }

    private static func collectHeadings(from markup: Markup, into headings: inout [SourceHeading]) {
        if let heading = markup as? Markdown.Heading {
            headings.append(SourceHeading(
                level: heading.level,
                text: renderedText(of: heading),
                line: heading.range?.lowerBound.line ?? 1,
            ))
            return
        }
        // The preview folds a quote into a single block: no heading inside
        // it becomes an outline row.
        if markup is BlockQuote { return }
        if let html = markup as? HTMLBlock {
            collectHTMLHeadings(from: html, into: &headings)
            return
        }
        for child in markup.children {
            collectHeadings(from: child, into: &headings)
        }
    }

    /// The heading's text as the preview shows it. `plainText` keeps the
    /// backticks of inline code.
    private static func renderedText(of markup: Markup) -> String {
        switch markup {
        case let code as InlineCode: code.code
        case let text as Markdown.Text: text.string
        case is SoftBreak, is LineBreak: " "
        case is InlineHTML: ""
        default: markup.children.map(renderedText(of:)).joined()
        }
    }

    /// `<h1>`…`<h6>` in a raw HTML block: the preview renders them as
    /// headings, so they are outline rows with lines of their own.
    private static func collectHTMLHeadings(from html: HTMLBlock, into headings: inout [SourceHeading]) {
        guard let headingPattern = try? NSRegularExpression(
            pattern: "<h([1-6])(?:\\s[^>]*)?>(.*?)</h\\1\\s*>",
            options: [.caseInsensitive, .dotMatchesLineSeparators],
        ), let tagPattern = try? NSRegularExpression(pattern: "<[^>]*>") else { return }
        let raw = html.rawHTML
        let firstLine = html.range?.lowerBound.line ?? 1
        let nsRaw = raw as NSString
        for match in headingPattern.matches(in: raw, range: NSRange(location: 0, length: nsRaw.length)) {
            let level = Int(nsRaw.substring(with: match.range(at: 1))) ?? 1
            let inner = nsRaw.substring(with: match.range(at: 2))
            let text = tagPattern.stringByReplacingMatches(
                in: inner,
                range: NSRange(location: 0, length: (inner as NSString).length),
                withTemplate: "",
            )
            let before = nsRaw.substring(to: match.range.location)
            let line = firstLine + before.utf8.reduce(0) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
            headings.append(SourceHeading(level: level, text: text, line: line))
        }
    }
}
