#if !os(macOS)
import Adwaita
import CAdwaita
import Foundation
@testable import SwiftyNotes
import Testing

/// Commands that used to damage the text around them, or the undo history.
struct EditingRegressionTests {
    /// The text after `action` with the first occurrence of `selected` (all of
    /// the text by default) selected.
    private static func apply(_ action: MarkdownFormattingAction, to text: String, selecting selected: String? = nil) throws -> String {
        let range = try #require(text.range(of: selected ?? text))
        let lower = text.distance(from: text.startIndex, to: range.lowerBound)
        let edit = MarkdownFormatting.edit(for: action, in: text, selection: lower ..< lower + (selected ?? text).count)
        var characters = Array(text)
        characters.replaceSubrange(edit.replacementRange, with: Array(edit.replacementText))
        #expect(edit.selectedRange.upperBound <= characters.count)
        return String(characters)
    }

    // MARK: - Formatting

    @Test("A link is taken apart only when it is all of the selection (#95)", arguments: [
        ("[a](x)", "a"),
        ("[a [b]](x(1))", "a [b]"),
        ("[a](x) and [b](y)", nil),
        ("[x](u) call me (now)", nil),
    ])
    func linkUnwrapping(text: String, label: String?) throws {
        let result = try Self.apply(.link, to: text)
        if let label {
            #expect(result == label)
        } else {
            #expect(result.contains(text))
        }
    }

    @Test("Code around whole lines closes on a line of its own (#96)")
    func codeFenceAroundLines() throws {
        let result = try Self.apply(.code, to: "one\ntwo\nthree", selecting: "one\ntwo\n")
        let lines = result.components(separatedBy: "\n")
        #expect(lines.filter { $0 == "```" }.count == 2)
        #expect(lines.last == "three")
    }

    @Test("Code around a fence uses a longer one")
    func codeAroundBackticks() throws {
        #expect(try Self.apply(.code, to: "a\n```\nb") == "````\na\n```\nb\n````")
        #expect(try Self.apply(.code, to: "a`b") == "``a`b``")
    }

    @Test("Markers stay balanced when the selection holds several spans (#97)", arguments: [
        (MarkdownFormattingAction.bold, "**a** and **b**", "**a and b**"),
        (.italic, "*a* and *b*", "*a and b*"),
        (.bold, "**a**", "a"),
        (.italic, "*a*", "a"),
        (.italic, "***a***", "**a**"),
        (.italic, "**a**", "***a***"),
        (.bold, "2 * 3", "**2 * 3**"),
    ])
    func emphasisStaysBalanced(action: MarkdownFormattingAction, text: String, expected: String) throws {
        #expect(try Self.apply(action, to: text) == expected)
    }

    @Test("Code on a fenced block removes the whole fence (#98)", arguments: [
        "```swift\nlet a = 1\n```", "~~~\nlet a = 1\n~~~", "```\nlet a = 1\n```",
    ])
    func fenceWithLanguageIsRemoved(text: String) throws {
        #expect(try Self.apply(.code, to: text) == "let a = 1")
    }

    @Test("Task List keeps the state of tasks (#99)")
    func taskListKeepsState() throws {
        #expect(try Self.apply(.taskList, to: "- [x] done\nplain") == "- [x] done\n- [ ] plain")
    }

    // MARK: - Outline

    @Test("Every heading gets an ID of its own (#102)")
    func slugsAreUnique() {
        var occurrences: [String: Int] = [:]
        let slugs = ["Step", "Step", "Step 2", "Step", "Step 2"].map { HeadingSlug.slug($0, occurrences: &occurrences) }
        #expect(Set(slugs).count == slugs.count)
        #expect(slugs.prefix(2) == ["step", "step-2"])
    }

    @Test("Headings with inline code keep their own lines (#103)")
    func headingsWithCodeKeepTheirLines() {
        let markdown = "# API\n## `foo`\nx\n## Notes\n## `bar`\n## foo\n## End"
        let headings = MarkdownOutlineExtractor.extract(
            markdown: markdown,
            blocks: MarkdownRenderer().blocks(for: markdown, darkAppearance: false),
        )
        #expect(headings.map(\.text) == ["API", "foo", "Notes", "bar", "foo", "End"])
        #expect(headings.map(\.line) == [1, 2, 4, 5, 6, 7])
    }

    @Test("A moved section does not become part of an underlined heading (#104)")
    func movedSectionStaysSeparate() throws {
        let markdown = "First\n---\na\n\n## Last\nb"
        func outline(_ text: String) -> [Heading] {
            MarkdownOutlineExtractor.extract(markdown: text, blocks: MarkdownRenderer().blocks(for: text, darkAppearance: false))
        }
        let moved = try #require(OutlineReorder.movedMarkdown(markdown, movingID: "last", beforeTargetID: "first", headings: outline(markdown)))
        #expect(outline(moved).map(\.text) == ["Last", "First"])
        #expect(moved.contains("b\n\nFirst\n---"))
    }

    // MARK: - In the window

    @MainActor
    private final class Rig {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let window: MainWindow
        var text: String { window.editor.buffer.text }

        init(_ name: String, _ contents: String...) throws {
            let repository = NotesRepository(notesDirectory: directory.appendingPathComponent("library", isDirectory: true))
            let notes = try contents.map { try repository.createNote(initialContent: $0) }
            let app = Application(id: "me.spaceinbox.swiftynotes.tests.editing.\(name)")
            try app.register()
            let state = AppState()
            state.select(noteID: notes[0].id)
            window = MainWindow(
                application: app,
                state: state,
                stateStore: WorkspaceStateStore(stateFileURL: directory.appendingPathComponent("workspace.json")),
                repository: repository,
                renderer: MarkdownRenderer(),
                autosave: AutosaveCoordinator(taskScheduler: { _, _ in {} }),
            )
            window.debugLoadInitialNotes()
        }

        deinit {
            _ = try? FileManager.default.removeItem(at: directory)
        }

        func type(_ string: String) {
            window.editor.buffer.placeCursor(at: text.unicodeScalars.count)
            window.editor.buffer.insertAtCursor(string)
        }
    }

    @Test("Pasting a URL over a link's address replaces the address (#100)") @MainActor
    func pastingOverPlaceholder() throws {
        let rig = try Rig("paste", "see [link text](https://) now")
        rig.window.editor.buffer.select(range: 16 ..< 24)
        rig.window.handleClipboardTextPaste(
            clipboardText: "https://real.org",
            selectedText: "https://",
            textBefore: "see [link text](",
        )
        #expect(rig.text == "see [link text](https://real.org) now")
    }

    @Test("Moving a section is one step to undo, and what came before stays undoable (#105)") @MainActor
    func movingSectionCanBeUndone() throws {
        let original = "## A\n\nä\n\n## B\n\nb\n"
        let rig = try Rig("move", original)
        rig.type("typed\n")
        _ = rig.window.debugPreviewText
        rig.window.reorderOutlineSection(movingID: "b", beforeTargetID: "a")
        #expect(rig.text.hasPrefix("## B"))
        rig.window.editor.buffer.undo()
        #expect(rig.text == original + "typed\n")
        while rig.window.editor.buffer.canUndo { rig.window.editor.buffer.undo() }
        #expect(rig.text == original)
    }

    @Test("Toggling a task is one step to undo, and what came before stays undoable (#106)") @MainActor
    func togglingTaskCanBeUndone() throws {
        let rig = try Rig("task", "- [ ] ä\n- [ ] b\n")
        rig.type("typed")
        rig.window.handleTaskCheckboxToggle(at: 1)
        #expect(rig.text == "- [ ] ä\n- [x] b\ntyped")
        rig.window.editor.buffer.undo()
        #expect(rig.text == "- [ ] ä\n- [ ] b\ntyped")
        while rig.window.editor.buffer.canUndo { rig.window.editor.buffer.undo() }
        #expect(rig.text == "- [ ] ä\n- [ ] b\n")
    }

    @Test("Undo does not reach into the previous note (#107)") @MainActor
    func undoStaysInItsNote() throws {
        let rig = try Rig("undo", "AAA")
        let buffer = rig.window.editor.buffer
        buffer.delete(range: 0 ..< 3)
        rig.window.createNote()
        let fresh = rig.text
        #expect(!buffer.canUndo)
        buffer.undo()
        #expect(rig.text == fresh)

        rig.type("typed")
        rig.window.duplicateSelectedNote()
        #expect(!buffer.canUndo)
    }

    @Test("Saving a note keeps its undo history") @MainActor
    func savingKeepsHistory() throws {
        let rig = try Rig("save", "AAA")
        rig.type("B")
        rig.window.debugEmitSaveClicked()
        rig.window.reloadFromDisk(announce: false)
        #expect(rig.text == "AAAB")
        #expect(rig.window.editor.buffer.canUndo)
    }

    @Test("The editor does not take the rows dragged inside the app (#140)") @MainActor
    func editorRefusesDraggedRows() throws {
        let rig = try Rig("drag", "AAA")
        let source = DragSource()
        source.setRowPayload("swiftynotes/note/x")
        let provider = try #require(gtk_drag_source_get_content(source.opaquePointer))
        let offered = try #require(gdk_content_provider_ref_formats(provider))
        defer { gdk_content_formats_unref(offered) }
        // What GtkTextView puts into its own drop target.
        #expect(gdk_content_formats_contain_gtype(offered, GType(16 << 2)) == 0)
        #expect(gdk_content_formats_get_mime_types(offered, nil) == nil)
        let target = DropTarget.forRowPayload()
        let accepted = try #require(gtk_drop_target_get_formats(target.opaquePointer))
        #expect(gdk_content_formats_match(accepted, offered) != 0)
        _ = rig
    }
}
#endif
