#if !os(macOS)
import Adwaita
import CAdwaita
import Foundation
@testable import SwiftyNotes
import Testing

/// Find and replace, and find in the preview.
struct SearchRegressionTests {
    // MARK: - Patterns

    private func found(_ query: String, in text: String, wholeWord: Bool = false, regex: Bool = true) -> [String] {
        MarkdownSearchEngine.matches(
            in: text, query: query, options: SearchOptions(wholeWord: wholeWord, regex: regex),
        ).map { String(text[$0]) }
    }

    @Test("Whole word holds for every side of an alternation (#109)")
    func wholeWordAlternation() {
        #expect(found("cat|dog", in: "cat catalog bobcat dog hotdog", wholeWord: true) == ["cat", "dog"])
        #expect(found("(cat)|(dog)s", in: "cats dogs cat", wholeWord: true) == ["dogs", "cat"])
    }

    @Test("A pattern with stray parentheses stays invalid with whole word on")
    func strayParentheses() {
        #expect(found("a)(b", in: "ab a b").isEmpty)
        #expect(found("a)(b", in: "ab a b", wholeWord: true).isEmpty)
    }

    @Test("^ and $ match at every line (#110)", arguments: ["\n", "\r\n"])
    func lineAnchors(lineBreak: String) {
        let text = ["# one", "text", "## two", "# three"].joined(separator: lineBreak)
        #expect(found("^#+ ", in: text) == ["# ", "## ", "# "])
        #expect(found("\\w+$", in: text) == ["one", "text", "two", "three"])
    }

    @Test("Without regex ^ and $ are ordinary characters")
    func plainAnchors() {
        #expect(found("^a$", in: "a\n^a$", regex: false) == ["^a$"])
    }

    // MARK: - Scrolling the preview

    @MainActor
    private final class Rig {
        let window: ApplicationWindow
        let preview: MarkdownPreview
        let bar: FindReplaceBar
        let controller: PreviewSearchController

        init(_ suffix: String, markdown: String) throws {
            let app = Application(id: "me.spaceinbox.swiftynotes.tests.searchregression.\(suffix)")
            try app.register()
            window = ApplicationWindow(application: app)
            preview = MarkdownPreview(remoteImageLoader: { _, _ in })
            bar = FindReplaceBar()
            window.setDefaultSize(width: 500, height: 400)
            window.setContent(preview.rootScroll)
            controller = PreviewSearchController(bar: bar, preview: preview)
            render(markdown)
            window.present()
            pump { preview.rootScroll.verticalAdjustment.upper > 1000 }
        }

        func render(_ markdown: String) {
            preview.render(blocks: MarkdownRenderer().blocks(for: markdown, darkAppearance: false))
        }

        func pump(until condition: () -> Bool) {
            for _ in 0 ..< 150 where !condition() {
                MainContext.pump(for: .milliseconds(20))
            }
        }

        /// Pumps until the preview has not moved for a while.
        func settle() {
            var still = 0
            var last = -1.0
            for _ in 0 ..< 200 where still < 15 {
                MainContext.pump(for: .milliseconds(20))
                let value = preview.rootScroll.verticalAdjustment.value
                still = value == last ? still + 1 : 0
                last = value
            }
        }

        /// Whether the first `text` in the preview's labels and code is on screen.
        func isOnScreen(_ text: String) -> Bool {
            func top(in widget: Widget) -> Double? {
                if let label = widget.tryCast(Label.self), let range = label.text.range(of: text) {
                    var rect = PangoRectangle()
                    let index = label.text.utf8.distance(from: label.text.startIndex, to: range.lowerBound)
                    pango_layout_index_to_pos(gtk_label_get_layout(label.opaquePointer), Int32(index), &rect)
                    return y(of: Double(rect.y) / Double(PANGO_SCALE), in: widget)
                }
                if let view = widget.tryCast(SourceView.self), let range = view.buffer.text.range(of: text) {
                    let line = view.buffer.text[..<range.lowerBound].filter { $0 == "\n" }.count
                    let lines = view.buffer.text.filter { $0 == "\n" }.count + 1
                    return y(of: Double(widget.height * line) / Double(lines), in: widget)
                }
                for child in widget.children() {
                    if let found = top(in: child) { return found }
                }
                return nil
            }
            func y(of offset: Double, in widget: Widget) -> Double? {
                var from = graphene_point_t(x: 0, y: Float(offset))
                var to = graphene_point_t()
                guard gtk_widget_compute_point(widget.widgetPointer, preview.rootScroll.widgetPointer, &from, &to) != 0 else { return nil }
                return Double(to.y)
            }
            guard let y = top(in: preview.rootScroll) else { return false }
            return y >= 0 && y < Double(preview.rootScroll.height) - 10
        }
    }

    private static let filler = (1 ... 60).map { "Paragraph number \($0)." }

    private static func document(around lines: [String], separator: String = "\n\n") -> String {
        (filler.prefix(30) + lines + filler.suffix(30)).joined(separator: separator)
    }

    /// `needle` between many lines that each start with `prefix`.
    private static func lines(_ prefix: String, _ separator: String, suffix: String = "") -> String {
        document(around: ["the needle is here"], separator: separator)
            .components(separatedBy: separator)
            .map { prefix + $0 + suffix }
            .joined(separator: separator)
    }

    private static func longRow(_ kind: String) -> String {
        switch kind {
        case "heading": "# Title\n\n" + lines("", "\n\n")
        case "quotes": lines("> ", "\n\n")
        case "list": lines("- ", "\n")
        case "tasks": lines("- [ ] ", "\n")
        case "nested tasks": "- [ ] top\n" + lines("  - [ ] ", "\n")
        case "code": "```\n" + lines("", "\n") + "\n```"
        case "table": "| a |\n|---|\n" + lines("| ", "\n", suffix: " |")
        case "formula": lines("", "\n\n").replacingOccurrences(of: "the needle", with: "with $x^2$ the needle")
        default: lines("", "\n\n")
        }
    }

    @Test("A match inside a long section scrolls into view (#114)", arguments: [
        "paragraphs", "heading", "quotes", "list", "tasks", "nested tasks", "code", "table", "formula",
    ]) @MainActor
    func matchInsideALongRow(kind: String) throws {
        let rig = try Rig("row-" + kind.replacing(" ", with: "-"), markdown: Self.longRow(kind))
        #expect(!rig.isOnScreen("needle"))
        rig.bar.debugTypeQuery("needle")
        rig.settle()
        #expect(rig.isOnScreen("needle"))

        // And back up to a match above.
        rig.bar.debugTypeQuery("number 1.")
        rig.settle()
        #expect(rig.isOnScreen("number 1."))
    }

    @Test("A match in a long note scrolls into view (#115)", arguments: [false, true]) @MainActor
    func matchInALongNote(withCode: Bool) throws {
        // Headings give every section a row of its own; a code block keeps the
        // note from being one label.
        let sections = (1 ... 400).map { number in
            "## Section \(number)\n\n" + String(repeating: "word \(number) ", count: 1 + number % 90) + (number == 371 ? "needle" : "")
        }
        let markdown = (withCode ? "```\ncode\n```\n\n" : "") + sections.joined(separator: "\n\n")
        let rig = try Rig("long-\(withCode)", markdown: markdown)
        #expect(rig.preview.debugUsesVirtualizedRows == withCode)
        #expect(rig.preview.debugUsesCustomTextLayout == !withCode)
        rig.bar.debugTypeQuery("needle")
        rig.settle()
        #expect(rig.isOnScreen("needle"))
        rig.bar.debugTypeQuery("Section 3")
        rig.settle()
        #expect(rig.isOnScreen("Section 3"))
    }

    @Test("Every kind of text is placed in a note drawn as one label (#115)") @MainActor
    func placesInOneLabel() throws {
        let sections = (1 ... 80).map { number in
            """
            ## Head\(number)x

            First\(number)x 👍🏽 text

            Second\(number)x

            > Quote\(number)x

            - Loose\(number)x

            - Item\(number)x
              - Nested\(number)x

            ---
            """
        }
        let rig = try Rig("one-label", markdown: sections.joined(separator: "\n\n"))
        #expect(rig.preview.debugUsesCustomTextLayout)
        for word in ["Head70x", "First10x", "Second75x", "Quote5x", "Loose60x", "Item20x", "Nested79x"] {
            rig.bar.debugTypeQuery(word)
            rig.settle()
            #expect(rig.isOnScreen(word), "\(word)")
        }
    }

    @Test("An edit moves the highlight and leaves the reader in place (#116)") @MainActor
    func highlightAfterAnEdit() throws {
        let markdown = Self.document(around: ["the needle is here"]) + "\n\nlast needle"
        let rig = try Rig("edit", markdown: markdown)
        rig.bar.debugTypeQuery("needle")
        // The entry reports the query once more after its typing delay.
        rig.settle()
        rig.bar.debugClickNext()
        rig.settle()
        #expect(rig.controller.debugActiveIndex == 1)
        let position = rig.preview.rootScroll.verticalAdjustment.value

        rig.render(markdown.replacingOccurrences(of: "number 2.", with: "number 2 with more words."))
        rig.controller.onPreviewRerendered()
        rig.settle()
        #expect(rig.preview.debugAppliedHighlightTexts == ["needle", "needle"])
        #expect(rig.preview.debugActiveHighlightTexts == ["needle"])
        #expect(rig.controller.debugActiveIndex == 1)
        #expect(abs(rig.preview.rootScroll.verticalAdjustment.value - position) < 60)
    }
}
#endif
