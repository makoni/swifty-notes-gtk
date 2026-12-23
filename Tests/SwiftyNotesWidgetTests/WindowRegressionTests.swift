#if !os(macOS)
import Adwaita
import CAdwaita
import CSpelling
import Foundation
@testable import SwiftyNotes
import Testing

/// The sidebar and what the windows do around the editor.
struct WindowRegressionTests {
    // MARK: - Rig

    @MainActor
    private final class Library {
        let directory: URL
        let repository: NotesRepository
        let window: MainWindow

        init(_ suffix: String, notes: [(folder: String, text: String)], folders: [String] = []) throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            repository = NotesRepository(notesDirectory: directory)
            for folder in Set(notes.map(\.folder)).subtracting([""]).union(folders).sorted() {
                try repository.createFolder(at: folder)
            }
            for note in notes {
                _ = try repository.createNote(initialContent: note.text, in: note.folder)
            }
            let app = Application(id: "me.spaceinbox.swiftynotes.tests.windowregression.\(suffix)")
            try app.register()
            window = MainWindow(
                application: app,
                state: AppState(),
                stateStore: WorkspaceStateStore(stateFileURL: directory.appendingPathComponent("workspace.json", isDirectory: false)),
                repository: repository,
                renderer: MarkdownRenderer(),
                autosave: AutosaveCoordinator(),
            )
            window.debugLoadInitialNotes()
        }

        isolated deinit {
            window.window.destroy()
            try? FileManager.default.removeItem(at: directory)
        }

        func note(_ title: String) throws -> Note {
            try #require(window.state.notes.first { $0.title == title })
        }

        func row(where matches: (SidebarItem) -> Bool) throws -> ListBoxRow {
            let found = window.sidebar.renderedItems.firstIndex(where: matches)
            let index = try #require(found)
            return try #require(window.sidebar.list.rowAt(index))
        }

        func row(ofNote title: String) throws -> ListBoxRow {
            try row { if case let .note(item) = $0 { item.note.title == title } else { false } }
        }

        func row(ofFolder path: String) throws -> ListBoxRow {
            try row { if case let .folder(folder) = $0 { folder.path == path } else { false } }
        }
    }

    @MainActor
    private static func pump(until condition: () -> Bool) {
        for _ in 0 ..< 150 where !condition() {
            MainContext.pump(for: .milliseconds(20))
        }
    }

    @MainActor
    private static func dropTargets(of widget: Widget) -> [UnsafeMutableRawPointer] {
        let controllers = gtk_widget_observe_controllers(widget.widgetPointer)!
        defer { g_object_unref(UnsafeMutableRawPointer(controllers)) }
        return (0 ..< g_list_model_get_n_items(controllers)).compactMap { index in
            guard let controller = g_list_model_get_item(controllers, index) else { return nil }
            // The widget keeps it.
            defer { g_object_unref(controller) }
            return g_type_check_instance_is_a(controller.assumingMemoryBound(to: GTypeInstance.self), gtk_drop_target_get_type()) != 0
                ? controller : nil
        }
    }

    /// Drops `payload` on `widget` the way GTK hands a drop around: it goes to
    /// the closest ancestor with a drop target, and stays there.
    @MainActor
    private static func drop(_ payload: SidebarDragPayload, on widget: Widget) throws {
        var receiver: Widget? = widget
        while let candidate = receiver, dropTargets(of: candidate).isEmpty { receiver = candidate.parent }
        let closest = try #require(receiver)
        let target = try #require(dropTargets(of: closest).last)
        var arguments = [GValue](repeating: GValue(), count: 4)
        g_value_init(&arguments[0], gtk_drop_target_get_type())
        g_value_set_object(&arguments[0], target)
        // The signal carries a GValue in a GValue.
        var text = GValue()
        g_value_init(&text, swifty_notes_drag_payload_get_type())
        g_value_set_string(&text, payload.encoded)
        g_value_init(&arguments[1], g_value_get_type())
        withUnsafePointer(to: &text) { g_value_set_boxed(&arguments[1], $0) }
        let double = GType(15 << 2) // G_TYPE_DOUBLE
        g_value_init(&arguments[2], double)
        g_value_init(&arguments[3], double)
        var accepted = GValue()
        g_value_init(&accepted, GType(5 << 2)) // G_TYPE_BOOLEAN
        g_signal_emitv(&arguments, g_signal_lookup("drop", gtk_drop_target_get_type()), 0, &accepted)
        g_value_unset(&text)
        for index in arguments.indices { g_value_unset(&arguments[index]) }
        // The move waits for the drop to finish.
        MainContext.pump(for: .milliseconds(50))
    }

    // MARK: - Sidebar

    @Test("A note dropped on another note goes to that note's folder (#138)") @MainActor
    func dropOnANote() throws {
        let library = try Library("droponnote", notes: [("Work", "# One"), ("Work", "# Two"), ("", "# Three")])
        library.window.state.setFolderExpanded("Work", expanded: true)
        library.window.refreshSidebar()

        try Self.drop(.note(library.note("One").id), on: library.row(ofNote: "Two"))
        #expect(try library.note("One").folderPath == "Work")
        try Self.drop(.note(library.note("Three").id), on: library.row(ofNote: "Two"))
        #expect(try library.note("Three").folderPath == "Work")
        // Its own folder is no move either.
        try Self.drop(.note(library.note("One").id), on: library.row(ofFolder: "Work"))
        #expect(try library.note("One").folderPath == "Work")
        // Past the rows is the root.
        try Self.drop(.note(library.note("One").id), on: library.window.sidebar.list)
        #expect(try library.note("One").folderPath == "")
    }

    @Test("Rendering the sidebar again adds no drop targets (#139)") @MainActor
    func dropTargetsDoNotPileUp() throws {
        let library = try Library("droptargets", notes: [("Work", "# One")])
        for _ in 0 ..< 5 { library.window.refreshSidebar() }
        #expect(Self.dropTargets(of: library.window.sidebar.list).count == 1)
        #expect(try Self.dropTargets(of: library.row(ofFolder: "Work")).count == 1)
    }

    @Test("A folder stays expanded when it is renamed or moved (#143)") @MainActor
    func expandedFoldersMove() throws {
        let library = try Library("expandedfolders", notes: [("Work/Deep", "# One")], folders: ["Work", "Archive", "Workshop"])
        let state = library.window.state
        for folder in ["Work", "Work/Deep", "Workshop"] { state.setFolderExpanded(folder, expanded: true) }
        library.window.refreshSidebar()

        library.window.renameFolder(at: "Work", to: "Job")
        #expect(state.expandedFolders == ["Job", "Job/Deep", "Workshop"])

        try Self.drop(.folder(path: "Job"), on: library.row(ofFolder: "Archive"))
        #expect(state.expandedFolders == ["Archive", "Archive/Job", "Archive/Job/Deep", "Workshop"])
        #expect(throws: Never.self) { try library.row(ofNote: "One") }
    }

    // MARK: - Opening a note

    /// One text for each way the preview lays out its rows.
    nonisolated static let longTexts: [(name: String, text: String)] = [
        ("stacked", (1 ... 60).map { "## Part \($0)\n\nneedle \($0)\n\n```\ncode\n```" }.joined(separator: "\n\n")),
        ("text", (1 ... 400).map { "Paragraph needle \($0)" }.joined(separator: "\n\n")),
        ("virtualized", (1 ... 400).map { "Paragraph needle \($0)\n\n```\ncode \($0)\n```" }.joined(separator: "\n\n")),
    ]

    @Test("Another note opens at its top, the same one stays where it is (#117)", arguments: [
        ("stacked", "text"), ("text", "text"), ("virtualized", "text"), ("text", "virtualized"), ("virtualized", "stacked"),
    ]) @MainActor
    func anotherNoteOpensAtItsTop(first: String, second: String) throws {
        let texts = Dictionary(uniqueKeysWithValues: Self.longTexts.map { ($0.name, $0.text) })
        let library = try Library("opens\(first)\(second)", notes: [("", "# First\n\n" + texts[first]!), ("", "# Second\n\n" + texts[second]!)])
        let window = library.window
        window.present()
        window.debugSelectViewMode(.preview)
        let adjustment = window.preview.rootScroll.verticalAdjustment
        try window.openNote(withID: library.note("First").id)
        Self.pump { adjustment.upper > 2000 && adjustment.value == 0 }
        MainContext.pump(for: .milliseconds(200))

        adjustment.value = 1500
        MainContext.pump(for: .milliseconds(200))
        #expect(adjustment.value > 1000)
        // Saving and reloading render the same note again.
        window.renderSelection()
        MainContext.pump(for: .milliseconds(300))
        #expect(adjustment.value > 1000)

        try window.openNote(withID: library.note("Second").id)
        MainContext.pump(for: .milliseconds(400))
        #expect(window.debugPreviewText.contains("Second"))
        #expect(adjustment.value == 0)
    }

    // MARK: - Quick jump

    @Test("Ctrl+G puts the open palette away instead of opening another (#142)", arguments: [false, true]) @MainActor
    func paletteToggles(external: Bool) throws {
        let library = try Library("palette\(external)", notes: [("", "# Doc\n\n## A\n\n## B")])
        let document = library.directory.appendingPathComponent("doc.markdown", isDirectory: false)
        try "# Doc\n\n## A".write(to: document, atomically: true, encoding: .utf8)
        let externalWindow = try external ? Self.externalWindow(document, "palette") : nil
        defer { externalWindow?.window.destroy() }
        let window = externalWindow?.window ?? library.window.window
        let palette = { externalWindow != nil ? externalWindow?.activeCommandPalette : library.window.activeCommandPalette }
        let press = { externalWindow?.openCommandPalette() ?? library.window.openCommandPalette() }
        if let externalWindow { externalWindow.present() } else { library.window.present() }
        MainContext.pump(for: .milliseconds(300))

        press()
        let first = try #require(palette())
        MainContext.pump(for: .milliseconds(400))
        #expect(adw_application_window_get_visible_dialog(UnsafeMutablePointer(window.opaquePointer)) != nil)
        press()
        #expect(palette() == nil || palette() === first)
        Self.pump { palette() == nil }
        #expect(palette() == nil)
        #expect(adw_application_window_get_visible_dialog(UnsafeMutablePointer(window.opaquePointer)) == nil)
        press()
        #expect(palette() != nil)
        // Typed into the search field, Ctrl+G is a signal of the field.
        MainContext.pump(for: .milliseconds(400))
        palette()?.debugEmitNextMatch()
        Self.pump { palette() == nil }
        #expect(palette() == nil)
    }

    // MARK: - Files in their own window

    @MainActor
    private static func externalWindow(_ file: URL, _ suffix: String) throws -> ExternalDocumentWindow {
        let app = Application(id: "me.spaceinbox.swiftynotes.tests.windowregression.external.\(suffix)")
        try app.register()
        return try ExternalDocumentWindow(
            application: app, fileURL: file, renderer: MarkdownRenderer(), autosave: AutosaveCoordinator(), autosaveDelay: .milliseconds(40),
        )
    }

    @Test("A checkbox in a file's window toggles the task and saves it (#136)") @MainActor
    func checkboxInAFileWindow() throws {
        let library = try Library("externalcheckbox", notes: [])
        let file = library.directory.appendingPathComponent("tasks.markdown", isDirectory: false)
        try "- [ ] a\n- [x] b".write(to: file, atomically: true, encoding: .utf8)
        let window = try Self.externalWindow(file, "checkbox")
        defer { window.window.destroy() }
        window.present()
        MainContext.pump(for: .milliseconds(200))
        window.preview.taskCheckboxToggleHandler?(0)
        window.preview.taskCheckboxToggleHandler?(1)
        #expect(window.debugEditorText == "- [x] a\n- [ ] b")
        Self.pump { !window.debugEditorModified }
        #expect(try String(contentsOf: file, encoding: .utf8) == "- [x] a\n- [ ] b")
        window.editor.buffer.undo()
        #expect(window.debugEditorText == "- [x] a\n- [x] b")
    }

    /// Closes the toast that shows, and tells whether there was one.
    @MainActor
    private static func dismissToast(in overlay: Widget) -> Bool {
        var stack = overlay.children()
        while let widget = stack.popLast() {
            guard String(cString: g_type_name_from_instance(UnsafeMutableRawPointer(widget.widgetPointer).assumingMemoryBound(to: GTypeInstance.self))) == "AdwToastWidget" else {
                continue
            }
            var inner = widget.children()
            while let child = inner.popLast() {
                if let button = child.tryCast(Button.self) {
                    button.emitClicked()
                    MainContext.pump(for: .milliseconds(600))
                    return true
                }
                inner.append(contentsOf: child.children())
            }
        }
        return false
    }

    @Test("A missing file or folder is reported once until it is back (#145)", arguments: [false, true]) @MainActor
    func missingFileIsReportedOnce(external: Bool) throws {
        let library = try Library("missing\(external)", notes: [("", "# One")])
        let away = library.directory.appendingPathExtension("away")
        defer { try? FileManager.default.removeItem(at: away) }
        let file = library.directory.appendingPathComponent("gone.markdown", isDirectory: false)
        try "text".write(to: file, atomically: true, encoding: .utf8)
        let externalWindow = try external ? Self.externalWindow(file, "missing") : nil
        defer { externalWindow?.window.destroy() }
        let overlay = externalWindow?.toastOverlay ?? library.window.toastOverlay
        externalWindow?.window.present()
        if externalWindow == nil { library.window.window.present() }
        MainContext.pump(for: .milliseconds(200))
        while Self.dismissToast(in: overlay) {}
        let poll = { externalWindow?.debugPollForExternalChanges() ?? library.window.debugPollForExternalChanges() }

        for _ in 0 ..< 2 {
            try FileManager.default.moveItem(at: library.directory, to: away)
            // A file in the way: the notes directory would be made anew.
            try Data().write(to: library.directory)
            for _ in 0 ..< 3 { poll() }
            MainContext.pump(for: .milliseconds(300))
            var shown = 0
            while Self.dismissToast(in: overlay) { shown += 1 }
            #expect(shown == 1)
            try FileManager.default.removeItem(at: library.directory)
            try FileManager.default.moveItem(at: away, to: library.directory)
            poll()
            MainContext.pump(for: .milliseconds(300))
            while Self.dismissToast(in: overlay) {}
        }
    }

    // MARK: - Settings

    @Test("Spell check goes back to the system language (#146)") @MainActor
    func spellCheckFollowsTheSystemAgain() throws {
        let app = Application(id: "me.spaceinbox.swiftynotes.tests.windowregression.spelling")
        try app.register()
        var editor = MarkdownEditor()
        guard let spelling = editor.spellChecking, let system = spelling.language,
              let other = SpellChecking.availableLanguages().first(where: { $0.code != system })
        else { return }
        var settings = AppSettings.default
        settings.spellCheckLanguage = other.code
        editor.applySettings(settings)
        #expect(spelling.language == other.code)
        settings.spellCheckLanguage = nil
        editor.applySettings(settings)
        #expect(spelling.language == system)
    }
}
#endif
