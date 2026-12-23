import Foundation
@testable import SwiftyNotes
import Testing

/// Notes whose preview used to show something the note does not say.
struct PreviewContentRegressionTests {
    private func blocks(_ markdown: String) -> [RenderedBlock] {
        MarkdownRenderer().blocks(for: markdown, darkAppearance: false)
    }

    /// Every list item as `marker text`, with a `+` in front of a loose one.
    private func items(_ markdown: String) -> [String] {
        blocks(markdown).compactMap {
            guard case let .listItem(text, _, marker, loose, _) = $0 else { return nil }
            return "\(loose ? "+" : "")\(marker) \(text.plainText)"
        }
    }

    private func code(_ markdown: String) -> [String] {
        blocks(markdown).compactMap {
            guard case let .codeBlock(code, _) = $0 else { return nil }
            return code
        }
    }

    private func drawnFormulas(_ markdown: String) -> [String] {
        blocks(markdown).flatMap { block -> [String] in
            switch block {
            case let .paragraph(text), let .listItem(text, _, _, _, _): text.mathSpans.map(\.tex)
            case let .math(tex): [tex]
            default: []
            }
        }
    }

    // MARK: - Where code ends

    @Test("Code in a list ends where the parser says (#118)", arguments: [
        "1. step\n\n    ```\n    code\n    ```\n\nafter $a$ text",
        "- step\n  ```\n  code\n  ```\n\nafter $a$ text",
        "- a\n  - b\n\n    ```\n    code\n    ```\n\nafter $a$ text",
        "1. step\n\n\t```\n\tcode\n\t```\n\nafter $a$ text",
        // The fence may follow the marker, and ends with its item.
        "- ```\n  code\n  ```\n\nafter $a$ text",
        "- ```\n  code\n\nafter $a$ text",
        "> ```\n> code\n\nafter $a$ text",
    ])
    func codeInAList(markdown: String) {
        #expect(drawnFormulas(markdown) == ["a"])
        #expect(drawnFormulas(markdown.replacingOccurrences(of: "\n", with: "\r\n")) == ["a"])
    }

    @Test("Code in a list hides its dollars, whatever its indent", arguments: [
        "1. step\n\n    ```\n    $a$\n    ```",
        "- ~~~\n  $a$\n  ~~~",
        "- a\n\n  ```\n  $a$\n\n  $b$\n  ```",
        "> ~~~\n> $a$\n> ~~~",
        "# Title\n    $a$",
    ])
    func codeInAListIsVerbatim(markdown: String) {
        #expect(MathSpanExtractor.extract(from: markdown).spans.isEmpty)
    }

    @Test("A line that starts with triple-backtick inline code is not a fence (#119)")
    func inlineCodeWithThreeBackticks() {
        #expect(drawnFormulas("```ls``` lists\n\nafter $a$ text") == ["a"])
        // Tildes may be followed by anything.
        #expect(drawnFormulas("~~~ls~~~ lists\n\nafter $a$ text").isEmpty)
    }

    @Test("Code blocks show their source, never placeholders (#120)", arguments: [
        ("1. step\n\n    ```\n    code\n    ```\n\nx\n\n```\nprice $a$ here\n```", "price $a$ here"),
        // Indented code after a rule is code to the parser only.
        ("***\n    price $a$ and $$b$$ here", "price $a$ and $$b$$ here"),
        ("***\n    one $a\n    b$ two\n    three", "three"),
    ])
    func codeShowsItsSource(markdown: String, expected: String) throws {
        let shown = try #require(code(markdown).last)
        #expect(shown.contains(expected))
        #expect(MathSpanExtractor.spanIndices(in: shown).isEmpty)
    }

    // MARK: - Tags and attributes

    @Test("A combining character after formatted text leaves the tags alone (#121)", arguments: [
        ("**می**‌خواهم", "می‌خواهم", "<b>می</b>‌خواهم"),
        ("**e**\u{301} x", "e\u{301} x", "<b>e</b>\u{301} x"),
        ("a <b>\u{338} c", "a <b>\u{338} c", nil),
    ])
    func combiningCharacterAfterATag(markdown: String, plainText: String, markup: String?) {
        guard case let .paragraph(text) = blocks(markdown).first else {
            Issue.record("No paragraph")
            return
        }
        #expect(text.plainText == plainText)
        if let markup { #expect(text.markup == markup) }
    }

    @Test("Quotes in addresses and titles come through whole (#125)")
    func quotesInAttributes() {
        guard case let .paragraph(link) = blocks("[x](<http://a.b/c\"d?e=1&f=2>)").first else {
            Issue.record("No paragraph")
            return
        }
        #expect(link.markup.hasPrefix("<a href=\"http://a.b/c&quot;d?e=1&amp;f=2\">"))

        let mixed = blocks("![a](1.png 'say \"hi\" > ok') tail")
        #expect(mixed.count == 2)
        #expect(mixed.first == .image(alt: "a", source: "1.png", title: "say \"hi\" > ok", style: .plain))
        #expect(mixed.last?.plainText == "tail" || mixed.last?.plainText == " tail")
    }

    @Test("Every image keeps its own title and alternative text (#124)")
    func imageMetadata() {
        let rendered = blocks("| x |\n|---|\n| ![a](1.png \"T1\") |\n\n![b](2.png)\n\n![](3.png \"T3\")")
        #expect(rendered.dropFirst() == [
            .image(alt: "b", source: "2.png", title: nil),
            .image(alt: "", source: "3.png", title: "T3"),
        ])
    }

    // MARK: - Lists

    @Test("Lists in code do not count (#122)")
    func listsInCode() {
        #expect(items("```\n1. x\n\n1. y\n```\n\n1. a\n2. b\n3. c") == ["1. a", "2. b", "3. c"])
        #expect(items("1. a\n   ```\n   x\n\n   y\n   ```\n1. b") == ["1. a", "2. b"])
    }

    @Test("A blank line sets items apart, and a number after it restarts the count")
    func spacedItems() {
        #expect(items("1. a\n2. b\n\n1. c\n2. d") == ["1. a", "2. b", "+1. c", "2. d"])
        #expect(items("- a\n- b\n\n- c") == ["- a", "- b", "+- c"])
        #expect(items("- a\n\n* b") == ["- a", "+- b"])
        #expect(items("- a\n\ntext\n\n- b") == ["- a", "- b"])
        #expect(items("1. a\n\n   - x\n\n   - y\n2. b") == ["1. a", "- x", "+- y", "+2. b"])
    }

    @Test("A paragraph that reads like a task stays a paragraph (#123)")
    func paragraphLikeATask() {
        #expect(blocks("Buy milk\n\n- [ ] Buy milk") == [
            .paragraph(RenderedText(markup: "Buy milk", plainText: "Buy milk")),
            .listItem(text: RenderedText(markup: "Buy milk", plainText: "Buy milk"), depth: 0, marker: "[ ]", loose: false, taskIndex: 0),
        ])
    }

    // MARK: - Typing

    @Test("An edit renders the same blocks as a fresh start", arguments: [
        ("see [foo] one\n\n[foo]: http://a.b\ntext", "see [foo] two\n\n[foo]: http://a.b\ntext"),
        ("see [foo] one\n\n> [foo]: http://a.b", "see [foo] two\n\n> [foo]: http://a.b"),
        ("see [foo bar] one\n\n[foo\nbar]: http://a.b", "see [foo bar] two\n\n[foo\nbar]: http://a.b"),
        ("see [foo] one\n\ntext", "see [foo] one\n\n[foo]: http://a.b"),
        ("only", ""),
        ("one\n\ntwo", "\n\n"),
        ("", "text"),
    ])
    func editsMatchAFreshRender(before: String, after: String) {
        var builder = IncrementalPreviewBlockBuilder()
        _ = builder.blocks(for: before, darkAppearance: false)
        #expect(builder.blocks(for: after, darkAppearance: false) == blocks(after))
    }

    @Test("Notes without link definitions still render only what changed")
    func incrementalRenderingStays() {
        var builder = IncrementalPreviewBlockBuilder()
        _ = builder.blocks(for: "one [a](b)\n\n[x] two", darkAppearance: false)
        _ = builder.blocks(for: "one [a](b)!\n\n[x] two", darkAppearance: false)
        #expect(builder.debugIncrementalRenderCount == 1)
    }
}
