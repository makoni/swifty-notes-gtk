import Foundation
import Markdown

/// Pure-function flipper for `[ ]` ↔ `[x]` task-list checkboxes
/// addressed by their 0-based index in document order. Used by the
/// preview's clickable-checkbox path: the preview hands the source
/// markdown plus the task-item index it bound to a click; this
/// service produces the rewritten markdown that gets persisted.
///
/// The index counts the task items the Markdown parser itself found —
/// ``taskItemLines(in:)`` — which is the same list the renderer numbers
/// its checkboxes from. A line-by-line scan would disagree with the
/// parser about task-shaped lines inside code blocks, HTML blocks and
/// comments, about `- [ ]x`, and about a tab after the bullet, and a
/// click would then rewrite (and save) a different line. Stray `[x]` /
/// `[ ]` text in prose is left alone for the same reason.
public enum TaskListToggle {
    public static func toggle(in markdown: String, atTaskIndex target: Int) -> String {
        let taskLines = taskItemLines(in: markdown)
        guard taskLines.indices.contains(target) else { return markdown }
        var lines = markdown.sourceLines
        let lineIndex = taskLines[target]
        guard lines.indices.contains(lineIndex),
              let markerRange = taskMarkerRange(in: lines[lineIndex])
        else { return markdown }
        let flipped = lines[lineIndex][markerRange] == "[ ]" ? "[x]" : "[ ]"
        lines[lineIndex].replaceSubrange(markerRange, with: flipped)
        return lines.joined(separator: "\n")
    }

    /// The 0-based source line of every task item in `markdown`, in
    /// document order. Math is cut out first, as the renderer does, so a
    /// task-shaped line inside `$$…$$` is not counted; the extraction keeps
    /// the line structure, so the numbers are lines of `markdown` itself.
    static func taskItemLines(in markdown: String) -> [Int] {
        guard let document = MarkdownDocumentParser.document(
            parsing: MathSpanExtractor.extract(from: markdown).markdown,
        ) else { return [] }
        return taskItemLines(in: document)
    }

    /// The same, for a document the caller has already parsed.
    static func taskItemLines(in document: Document) -> [Int] {
        var collector = TaskItemCollector()
        collector.visit(document)
        return collector.lines
    }

    /// The `[ ]` / `[x]` on a line the parser read as a task item. The
    /// parser only takes a box that directly follows the line's own list
    /// bullet and its spaces or tabs, so that is where it is looked for.
    private static func taskMarkerRange(in line: String) -> Range<String.Index>? {
        var idx = line.startIndex
        func skipBlanks() {
            while idx < line.endIndex, line[idx] == " " || line[idx] == "\t" {
                idx = line.index(after: idx)
            }
        }
        skipBlanks()
        guard idx < line.endIndex else { return nil }
        if line[idx] == "-" || line[idx] == "*" || line[idx] == "+" {
            idx = line.index(after: idx)
        } else {
            // Ordered list marker: digits followed by `.` or `)`.
            let numStart = idx
            while idx < line.endIndex, line[idx].isASCII, line[idx].isNumber {
                idx = line.index(after: idx)
            }
            guard idx > numStart, idx < line.endIndex, line[idx] == "." || line[idx] == ")" else {
                return nil
            }
            idx = line.index(after: idx)
        }
        let afterBullet = idx
        skipBlanks()
        guard idx > afterBullet, idx < line.endIndex, line[idx] == "[" else { return nil }
        let bracketStart = idx
        let middle = line.index(after: idx)
        guard middle < line.endIndex, [" ", "x", "X"].contains(line[middle]) else { return nil }
        let closing = line.index(after: middle)
        guard closing < line.endIndex, line[closing] == "]" else { return nil }
        return bracketStart..<line.index(after: closing)
    }
}

/// Collects the first line of every list item that carries a checkbox,
/// in document order — the order `PreviewHTMLFormatter` emits their `<li>`s.
private struct TaskItemCollector: MarkupWalker {
    var lines: [Int] = []

    mutating func visitListItem(_ listItem: ListItem) {
        if listItem.checkbox != nil {
            // An item without a range still takes its place in the count
            // (as line -1, which nothing toggles) so later ones keep theirs.
            lines.append((listItem.range?.lowerBound.line ?? 0) - 1)
        }
        descendInto(listItem)
    }
}
