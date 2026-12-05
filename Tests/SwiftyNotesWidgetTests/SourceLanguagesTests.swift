#if !os(macOS)
import Adwaita
import CAdwaita
import CGtkSource
import Foundation
@testable import SwiftyNotes
import Testing

/// The shell definition's quoted here-documents (see ``SourceLanguages``).
@Suite(.serialized)
struct SourceLanguagesTests {
    /// The start pattern of GtkSourceView 5.18's `unexpanded-here-doc`.
    private static let quotedHereDocumentStart = """
        <start extended="true" dupnames="true">
            (?&lt;!&lt;) &lt;&lt;-?\\s* (
              '(?P&lt;HDB&gt;[^']*)'    # 'EOF'
              | "(?P&lt;HDB&gt;[^"]*)"  # "EOF"
            )\\%{rb}
          </start>
        """

    @Test("the quoted here-document alternatives go into one branch reset")
    func quotedHereDocumentAlternativesGoIntoOneBranchReset() throws {
        let fixed = try #require(SourceLanguages.fixingShellHereDocuments(in: Self.quotedHereDocumentStart))
        #expect(fixed.contains("""
            (?|'(?P&lt;HDB&gt;[^']*)'    # 'EOF'
                  | "(?P&lt;HDB&gt;[^"]*)")  # "EOF"
            """))
        // Applied once: a fixed definition is left alone.
        #expect(SourceLanguages.fixingShellHereDocuments(in: fixed) == nil)
    }

    @Test("a definition without both quoted alternatives is left alone")
    func definitionWithoutBothAlternativesIsLeftAlone() {
        let unquotedOnly = "(?P&lt;HDB&gt;[^\\s()`&amp;|;&lt;&gt;\"'\\#]+) # EOF"
        #expect(SourceLanguages.fixingShellHereDocuments(in: unquotedOnly) == nil)
        // The same two patterns, but not as alternatives of one group.
        let apart = "'(?P&lt;HDB&gt;[^']*)' x \"(?P&lt;HDB&gt;[^\"]*)\""
        #expect(SourceLanguages.fixingShellHereDocuments(in: apart) == nil)
    }

    @Test("a shell code block is highlighted past a quoted here-document") @MainActor
    func shellCodeBlockIsHighlightedPastAQuotedHereDocument() throws {
        let app = Application(id: "me.spaceinbox.swiftynotes.tests.source-languages")
        try app.register()
        for quote in ["'", "\""] {
            let code = "cat <<\(quote)EOF\(quote)\n$HOME\nEOF\necho done\n"
            let preview = MarkdownPreview(remoteImageLoader: { _, _ in })
            preview.render(blocks: [.codeBlock(code: code, language: "bash")])
            let buffer = try #require(preview.codeBlockBuffers[0])
            #expect(buffer.language?.id == "sh")
            let pointer = UnsafeMutablePointer<GtkTextBuffer>(buffer.opaquePointer)
            var start = GtkTextIter()
            var end = GtkTextIter()
            gtk_text_buffer_get_bounds(pointer, &start, &end)
            gtk_source_buffer_ensure_highlight(UnsafeMutablePointer<GtkSourceBuffer>(buffer.opaquePointer), &start, &end)
            // `echo` after the here-document is a builtin again…
            #expect(Self.styleTagCount(in: pointer, at: code.distance(to: "echo")) > 0, "\(quote)")
            // …and the quoted body is not expanded.
            #expect(Self.styleTagCount(in: pointer, at: code.distance(to: "HOME")) == 0, "\(quote)")
        }
    }

    /// Highlighting styles text with anonymous tags; GtkSourceView's own
    /// context-class tags are named.
    @MainActor
    private static func styleTagCount(in buffer: UnsafeMutablePointer<GtkTextBuffer>, at offset: Int) -> Int {
        var iter = GtkTextIter()
        gtk_text_buffer_get_iter_at_offset(buffer, &iter, Int32(offset))
        var count = 0
        var node = gtk_text_iter_get_tags(&iter)
        let list = node
        defer { g_slist_free(list) }
        while let current = node {
            var name = GValue()
            g_value_init(&name, Self.stringType)
            g_object_get_property(current.pointee.data.assumingMemoryBound(to: GObject.self), "name", &name)
            if g_value_get_string(&name) == nil {
                count += 1
            }
            g_value_unset(&name)
            node = current.pointee.next
        }
        return count
    }

    /// G_TYPE_STRING, a macro Swift does not import:
    /// G_TYPE_MAKE_FUNDAMENTAL (16).
    private static let stringType = GType(16 << 2)
}

private extension String {
    func distance(to needle: String) -> Int {
        guard let range = range(of: needle) else { return 0 }
        return distance(from: startIndex, to: range.lowerBound)
    }
}
#endif
