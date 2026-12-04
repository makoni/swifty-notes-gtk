#if !os(macOS)
import Adwaita
import CAdwaita
import Foundation
@testable import SwiftyNotes
import Testing

/// GTK keeps a widget that leaves the window as the window's focus until
/// the next frame, then tabs into what is left: in the preview, a
/// selectable label whose whole text it selects. If the widget is freed
/// before that frame, GTK reads it after it is finalized (GNOME/gtk#5682).
/// Every place that takes a focused widget out of the window must hand the
/// focus on itself.
@Suite(.serialized)
struct ViewModeFocusTests {
    private typealias WidgetPointer = UnsafeMutablePointer<GtkWidget>

    @MainActor
    private static func focus(of window: ApplicationWindow) -> WidgetPointer? {
        gtk_root_get_focus(gtk_widget_get_root(window.widgetPointer))
    }

    /// The focus is nowhere, or on a widget still in the window: never on
    /// one that left it.
    @MainActor
    private static func focusIsInWindow(_ window: ApplicationWindow) -> Bool {
        guard let focus = focus(of: window) else { return true }
        return gtk_widget_get_root(focus) != nil
    }

    /// Long enough for the frame that runs GTK's deferred focus move.
    @MainActor
    private static func runFrames() {
        MainContext.pump(for: .milliseconds(200))
    }

    @MainActor
    private static func descendants(of widget: WidgetPointer) -> [WidgetPointer] {
        var result: [WidgetPointer] = []
        var child = gtk_widget_get_first_child(widget)
        while let current = child {
            result.append(current)
            result += descendants(of: current)
            child = gtk_widget_get_next_sibling(current)
        }
        return result
    }

    @MainActor
    private static func isLabel(_ widget: WidgetPointer) -> Bool {
        UnsafeMutableRawPointer(widget).withMemoryRebound(to: GTypeInstance.self, capacity: 1) {
            g_type_check_instance_is_a($0, gtk_label_get_type()) != 0
        }
    }

    @MainActor
    private static func labels(in widget: Widget) -> [WidgetPointer] {
        descendants(of: widget.widgetPointer).filter(isLabel)
    }

    @MainActor
    private static func label(containing text: String, in widget: Widget) -> WidgetPointer? {
        labels(in: widget).first { String(cString: gtk_label_get_text(OpaquePointer($0))).contains(text) }
    }

    /// The list row that shows `text`.
    @MainActor
    private static func row(showing text: String, in list: ListBox) -> WidgetPointer? {
        label(containing: text, in: list).flatMap { gtk_widget_get_ancestor($0, gtk_list_box_row_get_type()) }
    }

    /// Whether any label under `widget` has selected text.
    @MainActor
    private static func hasSelectedLabel(in widget: Widget) -> Bool {
        labels(in: widget).contains { label in
            var start: Int32 = 0
            var end: Int32 = 0
            return gtk_label_get_selection_bounds(OpaquePointer(label), &start, &end) != 0 && start != end
        }
    }

    /// Focuses `widget` the way a click does, without the select-all a
    /// label does when focus is grabbed.
    @MainActor
    private static func setFocus(_ widget: WidgetPointer) {
        gtk_root_set_focus(gtk_widget_get_root(widget), widget)
    }

    @MainActor
    private static func makeMainWindow(_ suffix: String, notes: [String] = []) throws -> MainWindow {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let repository = NotesRepository(notesDirectory: temp)
        for content in notes {
            _ = try repository.createNote(initialContent: content)
        }
        let app = Application(id: "me.spaceinbox.swiftynotes.tests.viewmodefocus.\(suffix)")
        try app.register()
        let window = MainWindow(
            application: app,
            state: AppState(),
            stateStore: WorkspaceStateStore(
                stateFileURL: temp.appendingPathComponent("workspace.json", isDirectory: false),
            ),
            repository: repository,
            renderer: MarkdownRenderer(),
            autosave: AutosaveCoordinator(),
        )
        window.present()
        window.debugLoadInitialNotes()
        return window
    }

    /// Loading a note queues focusing the editor; waits until that ran, so
    /// it does not move the focus a test sets up next.
    @MainActor
    private static func settle(_ window: MainWindow) {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while focus(of: window.window) != window.editor.view.widgetPointer, clock.now < deadline {
            MainContext.pump(for: .milliseconds(10))
        }
        runFrames()
    }

    /// Puts `markdown` in the editor and renders the preview.
    @MainActor
    private static func showMarkdown(_ markdown: String, in window: MainWindow) {
        window.debugSetEditorText(markdown)
        _ = window.debugPreviewText
        settle(window)
    }

    // MARK: - View modes

    @Test("Preview mode in a document window drops the focus of the editor it removes") @MainActor
    func documentWindowPreviewModeDropsEditorFocus() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let fileURL = temp.appendingPathComponent("Standalone.md", isDirectory: false)
        try "# Doc\n\nBody.".write(to: fileURL, atomically: true, encoding: .utf8)
        let app = Application(id: "me.spaceinbox.swiftynotes.tests.viewmodefocus.document")
        try app.register()
        let window = try ExternalDocumentWindow(
            application: app,
            fileURL: fileURL,
            renderer: MarkdownRenderer(),
            autosave: AutosaveCoordinator(),
        )
        window.present()
        _ = window.debugPreviewText
        window.debugFocusEditor()
        #expect(Self.focus(of: window.window) == window.editor.view.widgetPointer)

        window.debugSetViewMode(.preview)
        #expect(Self.focus(of: window.window) == nil)

        // No deferred move tabs into the preview's first heading.
        Self.runFrames()
        #expect(Self.focus(of: window.window) == nil)
        #expect(!Self.hasSelectedLabel(in: window.previewPaneContent))
        window.window.close()
    }

    @Test("Preview mode in the main window drops the focus of the editor it removes") @MainActor
    func mainWindowPreviewModeDropsEditorFocus() throws {
        let window = try Self.makeMainWindow("main")
        Self.showMarkdown("# Heading\n\nBody.", in: window)
        window.setViewMode(.split, animated: false)
        window.debugFocusEditor()
        #expect(Self.focus(of: window.window) == window.editor.view.widgetPointer)

        window.setViewMode(.preview, animated: false)
        #expect(Self.focus(of: window.window) == nil)

        Self.runFrames()
        #expect(Self.focus(of: window.window) == nil)
        #expect(!Self.hasSelectedLabel(in: window.previewPaneContent))
        window.window.close()
    }

    @Test("Preview mode keeps the focus a preview label had in split mode") @MainActor
    func previewModeKeepsPreviewFocus() throws {
        let window = try Self.makeMainWindow("keep")
        Self.showMarkdown("# Heading\n\nBody.", in: window)
        window.setViewMode(.split, animated: false)
        let body = try #require(Self.label(containing: "Body.", in: window.previewPaneContent))
        Self.setFocus(body)
        #expect(Self.focus(of: window.window) == body)

        window.setViewMode(.preview, animated: false)
        #expect(Self.focus(of: window.window) == body)

        Self.runFrames()
        #expect(Self.focus(of: window.window) == body)
        #expect(!Self.hasSelectedLabel(in: window.previewPaneContent))
        window.window.close()
    }

    @Test("Leaving preview mode hands the focus from the preview to the editor") @MainActor
    func leavingPreviewModeFocusesTheEditor() throws {
        let window = try Self.makeMainWindow("leave")
        Self.showMarkdown("# Heading\n\nBody.", in: window)
        window.setViewMode(.preview, animated: false)
        let body = try #require(Self.label(containing: "Body.", in: window.previewPaneContent))
        Self.setFocus(body)

        window.setViewMode(.editor, animated: false)
        #expect(Self.focusIsInWindow(window.window))

        Self.runFrames()
        #expect(Self.focus(of: window.window) == window.editor.view.widgetPointer)
        window.window.close()
    }

    // MARK: - Rebuilt rows

    @Test("A preview re-render drops the focus of a row it removes") @MainActor
    func previewRerenderDropsFocusOfRemovedRow() throws {
        let window = try Self.makeMainWindow("rerender")
        // The code block splits the text into two rows.
        Self.showMarkdown("# Heading\n\nFirst.\n\n```\ncode\n```\n\nLast paragraph.", in: window)
        window.setViewMode(.preview, animated: false)
        let last = try #require(Self.label(containing: "Last paragraph.", in: window.previewPaneContent))
        Self.setFocus(last)

        // The note changes: the last row goes.
        window.debugSetEditorText("# Heading\n\nFirst.")
        _ = window.debugPreviewText
        #expect(Self.label(containing: "Last paragraph.", in: window.previewPaneContent) == nil)
        #expect(Self.focusIsInWindow(window.window))

        Self.runFrames()
        #expect(Self.focusIsInWindow(window.window))
        #expect(!Self.hasSelectedLabel(in: window.previewPaneContent))
        window.window.close()
    }

    @Test("Folding a section in the outline keeps the focus on its heading's row") @MainActor
    func outlineFoldKeepsFocusOnTheHeading() throws {
        let window = try Self.makeMainWindow("outline")
        Self.showMarkdown("# Doc\n\n## Overview\n\n### Goals\n\nText.\n\n## Features\n\nMore.", in: window)
        let list = window.outlineSidebar.list
        let row = try #require(Self.row(showing: "Overview", in: list))
        _ = gtk_widget_grab_focus(row)
        #expect(Self.focus(of: window.window) == row)

        window.outlineSidebar.toggleCollapsed("overview")
        #expect(Self.focus(of: window.window) == Self.row(showing: "Overview", in: list))

        // Rows may be rebuilt again meanwhile; the focus follows each time.
        Self.runFrames()
        #expect(Self.focus(of: window.window) == Self.row(showing: "Overview", in: list))
        window.window.close()
    }

    @Test("Clicking an outline chevron leaves the focus where it was") @MainActor
    func outlineChevronDoesNotTakeFocusOnClick() throws {
        let window = try Self.makeMainWindow("chevron")
        Self.showMarkdown("# Doc\n\n## Overview\n\n### Goals\n\nText.", in: window)
        let buttons = Self.descendants(of: window.outlineSidebar.list.widgetPointer).filter { widget in
            UnsafeMutableRawPointer(widget).withMemoryRebound(to: GTypeInstance.self, capacity: 1) {
                g_type_check_instance_is_a($0, gtk_button_get_type()) != 0
            }
        }
        #expect(!buttons.isEmpty)
        #expect(buttons.allSatisfy { gtk_widget_get_focus_on_click($0) == 0 })
        window.window.close()
    }

    @Test("Re-rendering the notes list keeps the focus on the same note's row") @MainActor
    func notesListRenderKeepsFocusOnTheSameNote() throws {
        let window = try Self.makeMainWindow("notes", notes: ["# Alpha\n\nA.", "# Beta\n\nB."])
        Self.settle(window)
        let list = window.sidebar.list
        let row = try #require(Self.row(showing: "Beta", in: list))
        _ = gtk_widget_grab_focus(row)
        #expect(Self.focus(of: window.window) == row)

        window.refreshSidebar()
        #expect(Self.focus(of: window.window) == Self.row(showing: "Beta", in: list))

        Self.runFrames()
        #expect(Self.focus(of: window.window) == Self.row(showing: "Beta", in: list))
        window.window.close()
    }
}
#endif
