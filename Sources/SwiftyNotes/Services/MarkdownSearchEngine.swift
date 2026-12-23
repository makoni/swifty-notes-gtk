import Foundation

/// Search-time options that mirror the three toggle buttons exposed
/// in the search bar. Defaults match GNOME Text Editor's defaults:
/// case-insensitive, whole-word off, regex off.
public struct SearchOptions: Sendable, Equatable {
    public var caseSensitive: Bool = false
    public var wholeWord: Bool = false
    public var regex: Bool = false

    public init(caseSensitive: Bool = false, wholeWord: Bool = false, regex: Bool = false) {
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
        self.regex = regex
    }
}

/// A single hit inside one block. ``blockIndex`` refers to the
/// position inside the `[RenderedBlock]` slice the caller passed in,
/// ``range`` is a substring range over ``blockText`` — the engine's
/// searchable-text view of that block, which is *not* always the
/// same as ``RenderedBlock.plainText``.
///
/// We pin both the index and the text together so the highlighter
/// can produce a Pango-markup overlay without having to re-extract
/// the searchable text from the block.
public struct PreviewMatch: Sendable, Equatable {
    public let blockIndex: Int
    public let range: Range<String.Index>
    public let blockText: String

    public init(blockIndex: Int, range: Range<String.Index>, blockText: String) {
        self.blockIndex = blockIndex
        self.range = range
        self.blockText = blockText
    }

    /// ``range`` as Character offsets into ``blockText``.
    var characterRange: Range<Int> {
        let start = blockText.distance(from: blockText.startIndex, to: range.lowerBound)
        return start ..< start + blockText.distance(from: range.lowerBound, to: range.upperBound)
    }
}

/// Pure-logic search over an array of rendered blocks. No GTK
/// types involved — the engine is testable without a display.
///
/// Behaviour contract:
///   - Empty / whitespace-only query: returns `[]`.
///   - Default case-insensitive; ``SearchOptions.caseSensitive``
///     opts back into exact case.
///   - ``SearchOptions.wholeWord`` adds `\b...\b` boundaries.
///   - ``SearchOptions.regex`` interprets the query as a pattern;
///     unparsable patterns return `[]` (no throw — the search bar
///     surfaces "no matches" rather than an error dialog).
///   - Image, image-group, and thematic-break blocks are *not*
///     searched even though they have a `plainText` representation.
///     Their text is metadata, not document content, so matching by
///     it would confuse rather than help.
///   - List items search only the item's text payload, not the
///     bullet / number marker.
///   - Code blocks search only the code body, not the language
///     string prefix that `RenderedBlock.plainText` adds.
///   - Table cells are joined by `\n`, so cross-row matches don't
///     accidentally land on the pipe separator.
public enum MarkdownSearchEngine {
    public static func search(
        blocks: [RenderedBlock],
        query: String,
        options: SearchOptions = SearchOptions(),
    ) -> [PreviewMatch] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        guard let regex = compile(query: query, options: options) else {
            return []
        }

        var matches: [PreviewMatch] = []
        for (index, block) in blocks.enumerated() {
            guard let target = searchableText(for: block) else { continue }
            matches.append(contentsOf: collectMatches(in: target, regex: regex, blockIndex: index))
        }
        return matches
    }

    /// Plain-text overload used by the editor pane — the editor lives
    /// on raw markdown source, so the structured block walk doesn't
    /// apply. Returns ranges over the input string itself.
    ///
    /// Same option semantics as the block-based ``search(blocks:...)``:
    /// empty / whitespace-only query → empty, invalid regex → empty,
    /// no throw.
    public static func matches(
        in text: String,
        query: String,
        options: SearchOptions = SearchOptions(),
    ) -> [Range<String.Index>] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let regex = compile(query: query, options: options)
        else {
            return []
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: nsRange).compactMap { result in
            guard result.range.length > 0,
                  let range = Range(result.range, in: text)
            else { return nil }
            return range
        }
    }

    /// One match in the editor.
    struct EditorMatch {
        /// Unicode scalars, the unit of `GtkTextBuffer` offsets.
        let range: Range<Int>
        let result: NSTextCheckingResult
    }

    /// The same matches as ``matches(in:query:options:)``, with everything the
    /// editor needs to select and replace them.
    static func editorMatches(in text: String, query: String, options: SearchOptions) -> [EditorMatch] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let regex = compile(query: query, options: options)
        else { return [] }
        let results = regex.matches(in: text, options: [], range: NSRange(location: 0, length: text.utf16.count))
        // Matches come in order, so one walk over the text converts them all.
        var scalars = text.unicodeScalars.makeIterator()
        var scalarOffset = 0
        var utf16Offset = 0
        func advance(toUTF16 target: Int) -> Int {
            while utf16Offset < target, let scalar = scalars.next() {
                utf16Offset += UTF16.width(scalar)
                scalarOffset += 1
            }
            return scalarOffset
        }
        return results.compactMap { result -> EditorMatch? in
            guard result.range.length > 0 else { return nil }
            let lower = advance(toUTF16: result.range.location)
            let upper = advance(toUTF16: result.range.location + result.range.length)
            return EditorMatch(range: lower ..< upper, result: result)
        }
    }

    /// `template` with `$1` and the like filled in from the groups of `result`,
    /// which was found in `text`.
    static func expandedReplacement(_ template: String, for result: NSTextCheckingResult, in text: NSString) -> String {
        guard let regex = result.regularExpression else { return template }
        // Only the part of the text that the groups cover; a group in a
        // lookahead lies outside the match.
        let ranges = (0 ..< result.numberOfRanges).map { result.range(at: $0) }
        let present = ranges.filter { $0.location != NSNotFound }
        let start = present.map(\.location).min() ?? result.range.location
        let end = present.map { $0.location + $0.length }.max() ?? start
        var shifted = ranges.map { range in
            range.location == NSNotFound ? range : NSRange(location: range.location - start, length: range.length)
        }
        return regex.replacementString(
            for: NSTextCheckingResult.regularExpressionCheckingResult(
                ranges: &shifted,
                count: shifted.count,
                regularExpression: regex,
            ),
            in: text.substring(with: NSRange(location: start, length: end - start)),
            offset: 0,
            template: template,
        )
    }

    /// The slice of a block's text that's exposed to the user as
    /// readable content. Differs from ``RenderedBlock.plainText`` in
    /// three deliberate ways: code blocks omit the language prefix,
    /// list items omit the bullet marker, and tables use newlines
    /// between cells so pipe glyphs aren't searchable. `nil` means
    /// "this block has no content to search through" — image,
    /// image-group, thematic-break.
    static func searchableText(for block: RenderedBlock) -> String? {
        switch block {
        case .image, .imageGroup, .thematicBreak:
            return nil
        case let .heading(_, text),
             let .paragraph(text),
             let .blockquote(text):
            return text.plainText
        case let .math(tex):
            return tex
        case let .codeBlock(code, _):
            return code
        case let .listItem(text, _, _, _, _):
            return text.plainText
        case let .table(headers, rows, _):
            let headerLine = headers.map(\.plainText).joined(separator: "\n")
            let cellLines = rows.flatMap { row in
                row.map(\.plainText)
            }
            return ([headerLine] + cellLines).joined(separator: "\n")
        }
    }

    /// Compile the user's query + options into a NSRegularExpression
    /// the controller can re-use for richer operations such as
    /// regex-backref-aware replacement. Returns `nil` on invalid
    /// regex patterns.
    public static func compileRegex(query: String, options: SearchOptions) -> NSRegularExpression? {
        compile(query: query, options: options)
    }

    private static func compile(query: String, options: SearchOptions) -> NSRegularExpression? {
        var regexOptions: NSRegularExpression.Options = []
        var pattern = query
        if options.regex {
            // `^` and `$` stand for the ends of every line, as in other editors.
            regexOptions.insert(.anchorsMatchLines)
        } else {
            pattern = NSRegularExpression.escapedPattern(for: query)
        }
        if !options.caseSensitive {
            regexOptions.insert(.caseInsensitive)
        }
        // Compiled as typed first: the group below would pair up a stray
        // parenthesis such as the ones in `a)(b`.
        guard let regex = try? NSRegularExpression(pattern: pattern, options: regexOptions) else { return nil }
        guard options.wholeWord else { return regex }
        // The group keeps both boundaries on every side of a `cat|dog`.
        return try? NSRegularExpression(pattern: "\\b(?:\(pattern))\\b", options: regexOptions)
    }

    private static func collectMatches(
        in text: String,
        regex: NSRegularExpression,
        blockIndex: Int,
    ) -> [PreviewMatch] {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: nsRange).compactMap { result in
            guard result.range.length > 0,
                  let range = Range(result.range, in: text)
            else { return nil }
            return PreviewMatch(blockIndex: blockIndex, range: range, blockText: text)
        }
    }
}
