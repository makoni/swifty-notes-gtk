#if !os(macOS)
import Adwaita
import Foundation
@testable import SwiftyNotes
import Testing

/// Notes that used to crash the app, or make it treat the text as one line.
/// A crash ends the test process, which is how these fail.
struct HostileNoteTests {
    private static let windowsNote = """
    # Title

    1. one
    2. two

    1. again

    - [ ] task
    - [x] done
      - nested

    ```swift
    let price = "$a$"
    ```

    Inline $x
    + y$ and

    $$
    a
    b
    $$

    > quoted
    > $q$

    | a | b |
    |---|---|
    | 1 | 2 |

        indented

    ## Last
    end
    """

    private static func crlf(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: "\r\n")
    }

    private static func blocks(_ markdown: String) -> [RenderedBlock] {
        MarkdownRenderer().blocks(for: markdown, darkAppearance: false)
    }

    // MARK: - Windows line endings

    @Test("A note with Windows line endings renders like the same note without")
    func windowsLineEndingsRenderTheSame() {
        #expect(Self.blocks(Self.crlf(Self.windowsNote)) == Self.blocks(Self.windowsNote))
    }

    @Test("Moving any section before any other gives the same note with Windows line endings", arguments: [
        "# A\n\na\n\n# B\n\nb\n", "# A\n\na\n\n# B\n\nb", "# A\n## A1\nx\n# B\ny\n# C",
    ])
    func movingSectionsKeepsWindowsLineEndings(markdown: String) {
        func headings(_ text: String) -> [Heading] {
            MarkdownOutlineExtractor.extract(markdown: text, blocks: Self.blocks(text))
        }
        let windows = Self.crlf(markdown)
        #expect(headings(windows) == headings(markdown))
        var moves = 0
        for moving in headings(markdown) {
            for target in headings(markdown) {
                let expected = OutlineReorder.movedMarkdown(
                    markdown, movingID: moving.id, beforeTargetID: target.id, headings: headings(markdown),
                )
                let moved = OutlineReorder.movedMarkdown(
                    windows, movingID: moving.id, beforeTargetID: target.id, headings: headings(windows),
                )
                #expect(moved.map { Array($0.utf8) } == expected.map { Array(Self.crlf($0).utf8) })
                if moved != nil { moves += 1 }
            }
        }
        #expect(moves > 0)
    }

    @Test("Clicking a task checkbox changes its line in a note with Windows line endings")
    func togglingATaskWithWindowsLineEndings() {
        let toggled = TaskListToggle.toggle(in: "a\r\n\r\n- [ ] x\r\n- [ ] y\r\n", atTaskIndex: 1)
        #expect(toggled == "a\r\n\r\n- [ ] x\r\n- [x] y\r\n")
    }

    @Test("Every formatting action edits the same line with Windows line endings", arguments:
        MarkdownFormattingAction.allCases.filter { $0 != .table }, [0..<0, 4..<4, 9..<9, 0..<7, 4..<13])
    func formattingWithWindowsLineEndings(action: MarkdownFormattingAction, selection: Range<Int>) {
        // Character offsets are the same in both: `\r\n` is one Character.
        func apply(_ text: String) -> String {
            let edit = MarkdownFormatting.edit(for: action, in: text, selection: selection)
            let characters = Array(text)
            return String(characters[..<edit.replacementRange.lowerBound]) + edit.replacementText
                + String(characters[edit.replacementRange.upperBound...])
        }
        let text = "one\ntwo\nthree"
        #expect(Array(apply(Self.crlf(text)).utf8) == Array(Self.crlf(apply(text)).utf8))
    }

    @Test("Return continues lists, quotes and tables with Windows line endings, after a code block too", arguments: [
        "a\n\n- x", "a\n\n1. x", "a\n\n- [ ] x", "a\n\n> x", "| a |\n|---|\n| b |", "```\ncode\n```\n\n- x", "plain", "```\n- x",
    ])
    func returnWithWindowsLineEndings(text: String) {
        let windows = Self.crlf(text)
        let expected = MarkdownListContinuation.edit(in: text, selection: text.count..<text.count, softBreak: false)
        let edit = MarkdownListContinuation.edit(in: windows, selection: windows.count..<windows.count, softBreak: false)
        #expect(edit?.replacementRange == expected?.replacementRange)
        #expect(edit?.selectedRange == expected?.selectedRange)
        #expect(edit.map { Array($0.replacementText.utf8) } == expected.map { Array(Self.crlf($0.replacementText).utf8) })
    }

    // MARK: - Numbers that cannot be counted up

    @Test("Return after a list number at the end of the range inserts a plain line break")
    func returnAfterTheLargestNumber() {
        let text = "\(Int.max). x"
        #expect(MarkdownListContinuation.edit(in: text, selection: text.count..<text.count, softBreak: false) == nil)
        let largest = "999999998. x"
        #expect(MarkdownListContinuation.edit(in: largest, selection: largest.count..<largest.count, softBreak: false)?
            .replacementText.contains("999999999. ") == true)
    }

    @Test("Ordered lists with enormous numbers render", arguments: [
        "<ol start=\"9223372036854775807\"><li>a</li><li>b</li></ol>",
        "<ol start=\"-9223372036854775808\"><li>a</li></ol>",
        "1. a\n\n9223372036854775807. b\n\n1. c\n\n1. d",
        "999999999. a\n1. b",
    ])
    func enormousListNumbersRender(markdown: String) {
        #expect(!Self.blocks(markdown).isEmpty)
    }

    // MARK: - Nesting

    private static let nested: [String: String] = [
        "quotes": String(repeating: ">", count: 20000) + " x",
        "far too many quotes": String(repeating: ">", count: 300_000) + " x",
        "bullets": String(repeating: "- ", count: 15000) + "x",
        "numbers": String(repeating: "1. ", count: 10000) + "x",
        "emphasis": String(repeating: "*", count: 30000) + "x" + String(repeating: "*", count: 30000),
        "images": String(repeating: "![", count: 8000) + "x" + String(repeating: "](y)", count: 8000),
        "indented list": (0..<1200).map { String(repeating: "  ", count: $0) + "- x" }.joined(separator: "\n"),
        "HTML": String(repeating: "<ul><li>", count: 10000) + "x",
        "inline HTML": "a " + String(repeating: "<em>", count: 20000) + "x",
    ]

    @Test("A deeply nested note renders, outlines and toggles without overflowing the stack", arguments: nested.keys.sorted())
    func deepNestingIsSurvivable(name: String) throws {
        let markdown = try #require(Self.nested[name])
        let blocks = Self.blocks(markdown + "\n\n# End")
        #expect(!blocks.isEmpty)
        _ = MarkdownOutlineExtractor.extract(markdown: markdown, blocks: blocks)
        #expect(TaskListToggle.toggle(in: markdown, atTaskIndex: 0) == markdown)
    }

    @Test("Ordinary nesting and long emphasised paragraphs still render as before")
    func ordinaryNestingStillRenders() {
        let quotes = Self.blocks(String(repeating: "> ", count: 40) + "x")
        #expect(quotes == [.blockquote(.plain("x"))])

        let table = "| a |\n|---|\n" + String(repeating: "| **b** |\n", count: 2000)
        guard case let .table(_, rows, _)? = Self.blocks(table).first else {
            Issue.record("the table was not rendered as one")
            return
        }
        #expect(rows.count == 2000)
        #expect(rows.last?.first?.plainText == "b")
    }

    // MARK: - Images

    @Test("Images with absurd sizes and paths that are not files are survivable") @MainActor
    func hostileImagesAreSurvivable() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("folder"), withIntermediateDirectories: true)
        for (file, size) in [
            "tall.svg": #"width="1" height="9999999999""#,
            "wide.svg": #"width="99999999999999999999" height="1""#,
            "thin.svg": #"width="100000" height="0.0001""#,
            "fine.svg": #"width="20" height="10""#,
        ] {
            try "<svg xmlns=\"http://www.w3.org/2000/svg\" \(size)></svg>"
                .write(to: directory.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        for link in ["zero.svg", "zero.gif"] {
            try FileManager.default.createSymbolicLink(
                atPath: directory.appendingPathComponent(link).path, withDestinationPath: "/dev/zero",
            )
        }
        #expect(mkfifo(directory.appendingPathComponent("pipe.png").path, 0o600) == 0)
        #expect(PreviewImagePaintableLoader.svgDimensions(from: directory.appendingPathComponent("fine.svg"))?.width == 20)

        let app = Application(id: "me.spaceinbox.swiftynotes.tests.hostile.images")
        try app.register()
        let preview = MarkdownPreview()
        for name in [
            "tall.svg", "wide.svg", "thin.svg", "fine.svg", "/dev/zero", "zero.svg", "zero.gif", "pipe.png", "folder",
        ] {
            // On its own, and as a badge next to another one.
            for markdown in ["![](\(name))", "[![a](\(name))](http://a.b) [![b](\(name))](http://a.b)"] {
                preview.render(blocks: Self.blocks(markdown), baseDirectory: directory)
                #expect(preview.debugTopLevelWidgetCount > 0, "\(name)")
            }
        }
    }

    @Test("Text full of tags and `<` is parsed in time that grows with its length (#132)", arguments: ["<x>", "<", "<a/b", "<br>"])
    func manyAngleBracketsAreParsedQuickly(piece: String) {
        func time(_ count: Int) -> Duration {
            let html = "<div " + String(repeating: piece, count: count) + ">"
            return ContinuousClock().measure { _ = HTMLSubsetParser().parse(html) }
        }
        _ = time(100)
        // Eight times the text; the old parser took over fifty times as long.
        let short = max(time(4000), .milliseconds(5))
        #expect(time(32000) < short * 30)
    }
}
#endif
