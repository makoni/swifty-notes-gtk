import Adwaita
import Foundation

enum MarkdownFormattingAction: CaseIterable, Hashable {
    case heading
    case bold
    case italic
    case code
    case link
    case quote
    case bulletList
    case numberedList
    case taskList
    case table

    var accessibilityLabel: String {
        switch self {
        case .heading:
            "Heading".localized
        case .bold:
            "Bold".localized
        case .italic:
            "Italic".localized
        case .code:
            "Code".localized
        case .link:
            "Link".localized
        case .quote:
            "Quote".localized
        case .bulletList:
            "Bulleted List".localized
        case .numberedList:
            "Numbered List".localized
        case .taskList:
            "Task List".localized
        case .table:
            "Insert Table".localized
        }
    }

    var tooltip: String {
        switch self {
        case .heading:
            "Turn the current line into a heading".localized
        case .bold:
            "Wrap the selection in bold markdown".localized
        case .italic:
            "Wrap the selection in italic markdown".localized
        case .code:
            "Insert inline code or a fenced code block".localized
        case .link:
            "Insert a markdown link".localized
        case .quote:
            "Prefix the selected lines as a quote".localized
        case .bulletList:
            "Prefix the selected lines as a bulleted list".localized
        case .numberedList:
            "Prefix the selected lines as a numbered list".localized
        case .taskList:
            "Prefix the selected lines as a task list".localized
        case .table:
            "Insert a markdown table".localized
        }
    }

    var iconName: String? {
        switch self {
        case .bold:
            "format-text-bold-symbolic"
        case .italic:
            "format-text-italic-symbolic"
        case .link:
            "insert-link-symbolic"
        case .quote:
            "format-justify-left-symbolic"
        case .bulletList:
            "view-list-bullet-symbolic"
        case .numberedList:
            "view-list-ordered-symbolic"
        case .table:
            "table-symbolic"
        default:
            nil
        }
    }

    var shortLabel: String? {
        switch self {
        case .heading:
            "H1"
        case .quote:
            "Quote".localized
        case .code:
            "</>"
        case .bulletList:
            "Bullets".localized
        case .numberedList:
            "1."
        case .taskList:
            "[ ]"
        case .table:
            "Table".localized
        default:
            nil
        }
    }

    /// Name of the GApplication action (`app.<name>`) that applies this
    /// formatting, so a keyboard accelerator can reach it from any window.
    var shortcutActionName: String {
        switch self {
        case .heading: "format-heading"
        case .bold: "format-bold"
        case .italic: "format-italic"
        case .code: "format-code"
        case .link: "format-link"
        case .quote: "format-quote"
        case .bulletList: "format-bullet-list"
        case .numberedList: "format-numbered-list"
        case .taskList: "format-task-list"
        case .table: "format-table"
        }
    }

    /// GTK accelerator for this action, or `nil` when it has none. Bold,
    /// italic and link follow GNOME Text Editor, code follows GitHub, and
    /// quote follows Typora. Every key is a letter on purpose: GTK matches
    /// a `<Shift>` accelerator against the shifted keyval, so
    /// `<Primary><Shift>8` would never fire — the press arrives as
    /// `asterisk` on a US layout — while a letter's shifted keyval is just
    /// its upper case on any layout. Heading, task list and table stay
    /// toolbar-only for now.
    var accelerator: String? {
        switch self {
        case .bold: "<Primary>b"
        case .italic: "<Primary>i"
        case .link: "<Primary>k"
        case .code: "<Primary>e"
        case .quote: "<Primary><Shift>q"
        case .bulletList: "<Primary><Shift>l"
        case .numberedList: "<Primary><Shift>o"
        case .heading, .taskList, .table: nil
        }
    }
}

struct MarkdownFormattingEdit: Equatable {
    let replacementRange: Range<Int>
    let replacementText: String
    let selectedRange: Range<Int>
}

enum MarkdownFormatting {
    static func edit(
        for action: MarkdownFormattingAction,
        in text: String,
        selection: Range<Int>,
    ) -> MarkdownFormattingEdit {
        let normalizedSelection = normalize(selection, in: text)
        switch action {
        case .bold:
            return toggleInline(in: text, selection: normalizedSelection, prefix: "**", suffix: "**", placeholder: "bold")
        case .italic:
            return toggleInline(in: text, selection: normalizedSelection, prefix: "*", suffix: "*", placeholder: "emphasis")
        case .code:
            return toggleCode(in: text, selection: normalizedSelection)
        case .link:
            return toggleLink(in: text, selection: normalizedSelection)
        case .heading:
            return toggleLines(in: text, selection: normalizedSelection, action: action)
        case .quote:
            return toggleLines(in: text, selection: normalizedSelection, action: action)
        case .bulletList:
            return toggleLines(in: text, selection: normalizedSelection, action: action)
        case .numberedList:
            return toggleLines(in: text, selection: normalizedSelection, action: action)
        case .taskList:
            return toggleLines(in: text, selection: normalizedSelection, action: action)
        case .table:
            // Tables are inserted via ``MarkdownTableScaffold.insertion`` —
            // they aren't a simple text toggle and carry their own row/col
            // dimensions. This branch stays as a safe no-op for callers
            // that reach for the generic edit helper by mistake.
            assertionFailure("MarkdownFormattingAction.table must be routed through MarkdownTableScaffold.insertion(...)")
            return MarkdownFormattingEdit(
                replacementRange: normalizedSelection,
                replacementText: substring(in: text, range: normalizedSelection),
                selectedRange: normalizedSelection,
            )
        }
    }

    private static func toggleInline(
        in text: String,
        selection: Range<Int>,
        prefix: String,
        suffix: String,
        placeholder: String,
    ) -> MarkdownFormattingEdit {
        let selectedText = substring(in: text, range: selection)
        if let unwrappedText = unwrapEmphasis(selectedText, marker: prefix) {
            return MarkdownFormattingEdit(
                replacementRange: selection,
                replacementText: unwrappedText,
                selectedRange: selection.lowerBound ..< (selection.lowerBound + unwrappedText.count),
            )
        }

        // Parts of the selection that have the style already would end it early.
        let innerText = selectedText.isEmpty ? placeholder : removingEmphasis(from: selectedText, marker: prefix)
        let replacementText = prefix + innerText + suffix
        return MarkdownFormattingEdit(
            replacementRange: selection,
            replacementText: replacementText,
            selectedRange: selection.lowerBound ..< (selection.lowerBound + replacementText.count),
        )
    }

    private static func toggleCode(
        in text: String,
        selection: Range<Int>,
    ) -> MarkdownFormattingEdit {
        let selectedText = substring(in: text, range: selection)
        let lineBreak = text.preferredLineBreak
        if let unwrappedText = unwrapCode(selectedText) {
            return MarkdownFormattingEdit(
                replacementRange: selection,
                replacementText: unwrappedText,
                selectedRange: selection.lowerBound ..< (selection.lowerBound + unwrappedText.count),
            )
        }

        if selectedText.contains(where: \.isLineBreak) {
            // A fence needs a line of its own, so whole lines go inside.
            let lineRange = linesCovered(by: selection, in: text)
            let lines = substring(in: text, range: lineRange)
            let fence = String(repeating: "`", count: max(3, longestBacktickRun(in: lines) + 1))
            let replacementText = fence + lineBreak + lines + lineBreak + fence
            return MarkdownFormattingEdit(
                replacementRange: lineRange,
                replacementText: replacementText,
                selectedRange: lineRange.lowerBound ..< (lineRange.lowerBound + replacementText.count),
            )
        }
        let code = selectedText.isEmpty ? "code" : selectedText
        // Backticks inside need a longer delimiter, and a space when they
        // touch it.
        let run = longestBacktickRun(in: code)
        let delimiter = String(repeating: "`", count: run + 1)
        let padding = code.hasPrefix("`") || code.hasSuffix("`") ? " " : ""
        let replacementText = delimiter + padding + code + padding + delimiter
        return MarkdownFormattingEdit(
            replacementRange: selection,
            replacementText: replacementText,
            selectedRange: selection.lowerBound ..< (selection.lowerBound + replacementText.count),
        )
    }

    private static func toggleLink(
        in text: String,
        selection: Range<Int>,
    ) -> MarkdownFormattingEdit {
        let selectedText = substring(in: text, range: selection)
        if let label = linkLabel(in: selectedText) {
            return MarkdownFormattingEdit(
                replacementRange: selection,
                replacementText: label,
                selectedRange: selection.lowerBound ..< (selection.lowerBound + label.count),
            )
        }

        let label = selectedText.isEmpty ? "link text" : selectedText
        let urlPlaceholder = "https://"
        let replacementText = "[\(label)](\(urlPlaceholder))"
        return MarkdownFormattingEdit(
            replacementRange: selection,
            replacementText: replacementText,
            selectedRange: selection.lowerBound ..< (selection.lowerBound + replacementText.count),
        )
    }

    private static func toggleLines(
        in text: String,
        selection: Range<Int>,
        action: MarkdownFormattingAction,
    ) -> MarkdownFormattingEdit {
        let lineRange = linesCovered(by: selection, in: text)
        let block = substring(in: text, range: lineRange)
        let lines = block.split(omittingEmptySubsequences: false, whereSeparator: \.isLineBreak).map(String.init)
        let parsedLines = lines.map(parseBlockLine)
        let shouldRemove = parsedLines.allSatisfy { line in
            matches(action: action, line: line)
        }

        let replacementLines = parsedLines.enumerated().map { index, line in
            transform(line: line, action: action, index: index, shouldRemove: shouldRemove)
        }.joined(separator: text.preferredLineBreak)
        return MarkdownFormattingEdit(
            replacementRange: lineRange,
            replacementText: replacementLines,
            selectedRange: lineRange.lowerBound ..< (lineRange.lowerBound + replacementLines.count),
        )
    }

    private static func linesCovered(by selection: Range<Int>, in text: String) -> Range<Int> {
        let count = text.count
        let lowerBound = max(0, min(selection.lowerBound, count))
        let upperBound = max(0, min(selection.upperBound, count))
        let lastSelectedOffset = upperBound > lowerBound ? upperBound - 1 : upperBound
        let start = lineStart(containing: lowerBound, in: text)
        let end = lineEnd(containing: lastSelectedOffset, in: text)
        return start ..< end
    }

    private static func lineStart(containing offset: Int, in text: String) -> Int {
        let clamped = max(0, min(offset, text.count))
        let endIndex = index(at: clamped, in: text)
        let prefix = text[..<endIndex]
        return (prefix.lastIndex(where: \.isLineBreak).map { text.distance(from: text.startIndex, to: text.index(after: $0)) }) ?? 0
    }

    private static func lineEnd(containing offset: Int, in text: String) -> Int {
        let clamped = max(0, min(offset, text.count))
        let startIndex = index(at: clamped, in: text)
        guard let newlineIndex = text[startIndex...].firstIndex(where: \.isLineBreak) else {
            return text.count
        }
        return text.distance(from: text.startIndex, to: newlineIndex)
    }

    private static func substring(in text: String, range: Range<Int>) -> String {
        let normalized = normalize(range, in: text)
        let start = index(at: normalized.lowerBound, in: text)
        let end = index(at: normalized.upperBound, in: text)
        return String(text[start ..< end])
    }

    private static func normalize(_ range: Range<Int>, in text: String) -> Range<Int> {
        let count = text.count
        let lower = max(0, min(range.lowerBound, count))
        let upper = max(lower, min(range.upperBound, count))
        return lower ..< upper
    }

    private static func index(at offset: Int, in text: String) -> String.Index {
        text.index(text.startIndex, offsetBy: max(0, min(offset, text.count)))
    }

    /// Positions of the runs of `*` that can open or close emphasis, outside
    /// code spans. A run with space on both sides is a bullet or a star.
    private static func emphasisRuns(in text: [Character]) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var index = 0
        while index < text.count {
            switch text[index] {
            case "\\":
                index += 2
            case "`":
                let end = endOfRun(at: index, in: text)
                index = endOfCodeSpan(openedBy: index ..< end, in: text) ?? end
            case "*":
                let end = endOfRun(at: index, in: text)
                let spaceBefore = index == 0 || text[index - 1].isWhitespace
                let spaceAfter = end == text.count || text[end].isWhitespace
                if !(spaceBefore && spaceAfter) {
                    runs.append(index ..< end)
                }
                index = end
            default:
                index += 1
            }
        }
        return runs
    }

    private static func endOfRun(at start: Int, in text: [Character]) -> Int {
        var end = start
        while end < text.count, text[end] == text[start] { end += 1 }
        return end
    }

    private static func endOfCodeSpan(openedBy opening: Range<Int>, in text: [Character]) -> Int? {
        var index = opening.upperBound
        while index < text.count {
            guard text[index] == "`" else {
                index += 1
                continue
            }
            let end = endOfRun(at: index, in: text)
            if end - index == opening.count { return end }
            index = end
        }
        return nil
    }

    /// Whether a run of stars carries `marker`: `***` is both.
    private static func carries(_ marker: String, run: Range<Int>) -> Bool {
        marker.count == 2 ? run.count >= 2 : !run.count.isMultiple(of: 2)
    }

    /// The text without the markers around it, if they are one pair.
    private static func unwrapEmphasis(_ text: String, marker: String) -> String? {
        let characters = Array(text)
        guard characters.count >= marker.count * 2 else { return nil }
        let runs = emphasisRuns(in: characters).filter { carries(marker, run: $0) }
        if runs.count == 2, runs[0].lowerBound == 0, runs[1].upperBound == characters.count {
            return String(characters[marker.count ..< characters.count - marker.count])
        }
        // Just the markers, with nothing between them.
        return text == marker + marker ? "" : nil
    }

    private static func removingEmphasis(from text: String, marker: String) -> String {
        var characters = Array(text)
        let runs = emphasisRuns(in: characters).filter { carries(marker, run: $0) }
        guard runs.count.isMultiple(of: 2) else { return text }
        for run in runs.reversed() {
            characters.removeSubrange(run.lowerBound ..< run.lowerBound + marker.count)
        }
        return String(characters)
    }

    private static func longestBacktickRun(in text: String) -> Int {
        var longest = 0
        var current = 0
        for character in text {
            current = character == "`" ? current + 1 : 0
            longest = max(longest, current)
        }
        return longest
    }

    /// The code inside `text` when it is exactly one fenced block or one code
    /// span.
    private static func unwrapCode(_ text: String) -> String? {
        if let block = unwrapFencedBlock(text) { return block }
        let characters = Array(text)
        guard characters.first == "`" else { return nil }
        let opening = 0 ..< endOfRun(at: 0, in: characters)
        guard endOfCodeSpan(openedBy: opening, in: characters) == characters.count else { return nil }
        var code = characters[opening.upperBound ..< characters.count - opening.count]
        // Markdown drops one space on each side; it is there for backticks.
        if opening.count > 1, code.count > 2, code.first == " ", code.last == " " {
            code = code.dropFirst().dropLast()
        }
        return String(code)
    }

    private static func unwrapFencedBlock(_ text: String) -> String? {
        // Lines with their line breaks, to give back what was there.
        var lines: [Substring] = []
        var rest = text[...]
        while !rest.isEmpty {
            let end = rest.firstIndex(where: \.isLineBreak).map { rest.index(after: $0) } ?? rest.endIndex
            lines.append(rest[..<end])
            rest = rest[end...]
        }
        guard lines.count >= 2, let opening = fence(in: lines[0]) else { return nil }
        let closing = lines.dropFirst().firstIndex { line in
            guard let candidate = fence(in: line) else { return false }
            return candidate.character == opening.character && candidate.length >= opening.length && candidate.info.isEmpty
        }
        guard closing == lines.count - 1 else { return nil }
        var code = lines[1 ..< lines.count - 1].joined()
        // The line break before the closing fence goes with it, unless
        // another one follows the fence.
        if lines[lines.count - 1].last?.isLineBreak != true, code.last?.isLineBreak == true {
            code.removeLast()
        }
        return code
    }

    private static func fence(in line: Substring) -> (character: Character, length: Int, info: String)? {
        let trimmed = line.drop { $0 == " " }
        guard line.count - trimmed.count <= 3, let character = trimmed.first, character == "`" || character == "~" else { return nil }
        let length = trimmed.prefix { $0 == character }.count
        let info = trimmed.dropFirst(length).trimmingCharacters(in: .whitespacesAndNewlines)
        guard length >= 3, character == "~" || !info.contains("`") else { return nil }
        return (character, length, info)
    }

    /// The label when `text` is exactly one link with a label and an address.
    static func linkLabel(in text: String) -> String? {
        let characters = Array(text)
        guard characters.first == "[",
              let labelEnd = closingBracket(of: 0, open: "[", close: "]", in: characters),
              labelEnd > 1, labelEnd + 1 < characters.count, characters[labelEnd + 1] == "(",
              let end = closingBracket(of: labelEnd + 1, open: "(", close: ")", in: characters),
              end == characters.count - 1, end > labelEnd + 2
        else { return nil }
        return String(characters[1 ..< labelEnd])
    }

    private static func closingBracket(of start: Int, open: Character, close: Character, in text: [Character]) -> Int? {
        var depth = 0
        var index = start
        while index < text.count {
            switch text[index] {
            case "\\":
                index += 1
            case "`" where open == "[":
                let end = endOfRun(at: index, in: text)
                index = (endOfCodeSpan(openedBy: index ..< end, in: text) ?? end) - 1
            case open:
                depth += 1
            case close:
                depth -= 1
                if depth == 0 { return index }
            default:
                break
            }
            index += 1
        }
        return nil
    }

    private static func matches(action: MarkdownFormattingAction, line: ParsedBlockLine) -> Bool {
        switch action {
        case .heading:
            if case .heading(level: 1) = line.kind { return true }
            return false
        case .quote:
            if case .quote = line.kind { return true }
            return false
        case .bulletList:
            if case .bulletList = line.kind { return true }
            return false
        case .numberedList:
            if case .numberedList = line.kind { return true }
            return false
        case .taskList:
            if case .taskList = line.kind { return true }
            return false
        case .bold, .italic, .code, .link, .table:
            return false
        }
    }

    private static func transform(
        line: ParsedBlockLine,
        action: MarkdownFormattingAction,
        index: Int,
        shouldRemove: Bool,
    ) -> String {
        let baseContent = line.content
        if shouldRemove {
            return line.indentation + baseContent
        }

        let prefix = switch action {
        case .heading:
            "# "
        case .quote:
            "> "
        case .bulletList:
            "- "
        case .numberedList:
            "\(index + 1). "
        case .taskList:
            if case .taskList(checked: true) = line.kind { "- [x] " } else { "- [ ] " }
        case .bold, .italic, .code, .link, .table:
            ""
        }
        return line.indentation + prefix + baseContent
    }

    private static func parseBlockLine(_ line: String) -> ParsedBlockLine {
        let indentation = String(line.prefix { $0 == " " || $0 == "\t" })
        let contentStart = line.index(line.startIndex, offsetBy: indentation.count)
        let trimmed = String(line[contentStart...])

        if let match = trimmed.wholeMatch(of: /^(#{1,6})\s+(.*)$/) {
            return ParsedBlockLine(
                indentation: indentation,
                content: String(match.2),
                kind: .heading(level: match.1.count),
            )
        }

        if let match = trimmed.wholeMatch(of: /^>\s+(.*)$/) {
            return ParsedBlockLine(
                indentation: indentation,
                content: String(match.1),
                kind: .quote,
            )
        }

        if let match = trimmed.wholeMatch(of: /^(?:[-+*]|\d+\.)\s+\[([xX ])\]\s+(.*)$/) {
            return ParsedBlockLine(
                indentation: indentation,
                content: String(match.2),
                kind: .taskList(checked: match.1.lowercased() == "x"),
            )
        }

        if let match = trimmed.wholeMatch(of: /^([-+*])\s+(.*)$/) {
            return ParsedBlockLine(
                indentation: indentation,
                content: String(match.2),
                kind: .bulletList,
            )
        }

        if let match = trimmed.wholeMatch(of: /^(\d+)\.\s+(.*)$/) {
            return ParsedBlockLine(
                indentation: indentation,
                content: String(match.2),
                kind: .numberedList,
            )
        }

        return ParsedBlockLine(
            indentation: indentation,
            content: trimmed,
            kind: .none,
        )
    }
}

private struct ParsedBlockLine {
    let indentation: String
    let content: String
    let kind: ParsedBlockKind
}

private enum ParsedBlockKind {
    case none
    case heading(level: Int)
    case quote
    case bulletList
    case numberedList
    case taskList(checked: Bool)
}
