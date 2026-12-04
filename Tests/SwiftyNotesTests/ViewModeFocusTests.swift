#if !os(macOS)
import Adwaita
import CAdwaita
import Foundation
@testable import SwiftyNotes
import Testing

/// Switching to preview-only mode takes the editor pane out of the window.
/// GTK keeps a removed widget as the window's focus until the next frame,
/// then tabs into the preview, where its first heading — a selectable
/// label — gets its whole text selected. If the pane is freed before that
/// frame, GTK reads the freed focus widget. Both windows must drop the
/// focus themselves before the pane goes.
@Suite(.serialized)
struct ViewModeFocusTests {
    @MainActor
    private static func focus(of window: ApplicationWindow) -> UnsafeMutablePointer<GtkWidget>? {
        gtk_root_get_focus(gtk_widget_get_root(window.widgetPointer))
    }

    /// Runs a few frames, enough for GTK's deferred focus move.
    @MainActor
    private static func runFrames() {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(200))
        while clock.now < deadline {
            MainContext.pump(for: .milliseconds(10))
        }
    }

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
        #expect(Self.focus(of: window.window) != nil)

        window.debugSetViewMode(.preview)
        #expect(Self.focus(of: window.window) == nil)

        // No deferred move tabs into the preview's first heading.
        Self.runFrames()
        #expect(Self.focus(of: window.window) == nil)
        window.window.close()
    }

    @Test("Preview mode in the main window drops the focus of the editor it removes") @MainActor
    func mainWindowPreviewModeDropsEditorFocus() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let app = Application(id: "me.spaceinbox.swiftynotes.tests.viewmodefocus.main")
        try app.register()
        let window = MainWindow(
            application: app,
            state: AppState(),
            stateStore: WorkspaceStateStore(
                stateFileURL: temp.appendingPathComponent("workspace.json", isDirectory: false),
            ),
            repository: NotesRepository(notesDirectory: temp),
            renderer: MarkdownRenderer(),
            autosave: AutosaveCoordinator(),
        )
        window.present()
        window.debugLoadInitialNotes()
        window.setViewMode(.split, animated: false)
        window.debugFocusEditor()
        #expect(Self.focus(of: window.window) != nil)

        window.setViewMode(.preview, animated: false)
        #expect(Self.focus(of: window.window) == nil)

        Self.runFrames()
        #expect(Self.focus(of: window.window) == nil)
        window.window.close()
    }
}
#endif
