#if !os(macOS)
import Adwaita
import Foundation
@testable import SwiftyNotes
import Testing

/// Text typed before autosave runs must survive whatever the user does next.
@MainActor
struct UnsavedEditsTests {
    /// A window over notes A (selected) and B whose autosave never fires.
    @MainActor
    private final class Rig {
        let directory: URL
        let repository: NotesRepository
        let window: MainWindow
        let a: Note
        let b: Note

        init(_ name: String) throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            repository = NotesRepository(notesDirectory: directory.appendingPathComponent("library", isDirectory: true))
            try repository.createFolder(at: "Work")
            a = try repository.createNote(initialContent: "AAA", in: "Work")
            b = try repository.createNote(initialContent: "BBB")
            let app = Application(id: "me.spaceinbox.swiftynotes.tests.unsaved.\(name)")
            try app.register()
            let state = AppState()
            state.select(noteID: a.id)
            state.setFolderExpanded("Work", expanded: true)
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

        /// What another process sees.
        func contents() throws -> [UUID: String] {
            let notes = try NotesRepository(notesDirectory: repository.notesDirectoryURL).loadNotes()
            return Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0.content) })
        }

        func trash(_ content: String) throws -> Note {
            let note = try repository.createNote(initialContent: content)
            try repository.moveToTrash(note: note)
            window.reloadFromDisk(announce: false)
            return try #require(window.state.trashedNotes.first { $0.id == note.id })
        }

        /// Makes saving A fail until `body` returns.
        func withUnwritableNoteA(_ body: () throws -> Void) throws {
            let path = repository.noteDirectoryURL(for: a).path(percentEncoded: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path) }
            try body()
        }
    }

    // MARK: - Leaving a note

    enum Departure: CaseIterable {
        case select, activateRow, create, createInFolder, duplicate, previewTrash, move, renameFolder, deleteOther, rename, close
    }

    @Test("Edits are saved before anything replaces the text or reloads the notes", arguments: Departure.allCases)
    func editsAreSavedBeforeLeavingTheNote(departure: Departure) throws {
        let rig = try Rig("leave\(departure)")
        let window = rig.window
        let trashed = try rig.trash("TRASHED")
        window.debugSetEditorText("EDITED")

        switch departure {
        case .select:
            window.selectNote(at: try #require(window.displayedNotes.firstIndex { $0.id == rig.b.id }))
        case .activateRow:
            window.activateSidebarRow(at: try #require(window.sidebar.renderedItems.firstIndex {
                if case let .note(item) = $0 { item.note.id == rig.b.id } else { false }
            }))
        case .create: window.createNote()
        case .createInFolder: window.createNote(in: "Work")
        case .duplicate: window.duplicateSelectedNote()
        case .previewTrash: window.previewTrashedNote(trashed)
        case .move: window.moveNote(rig.a, to: "")
        case .renameFolder: window.renameFolder(at: "Work", to: "Job")
        case .deleteOther: window.delete(note: rig.b)
        case .rename: window.renameSelectedNote(to: "EDITED")
        case .close: #expect(!window.handleCloseRequest())
        }

        #expect(try rig.contents()[rig.a.id] == "EDITED")
        if departure == .duplicate {
            #expect(window.debugEditorText == "EDITED")
            #expect(window.state.selectedNoteID != rig.a.id)
        }
        if [.select, .activateRow].contains(departure) {
            #expect(window.debugEditorText == "BBB")
        }
    }

    @Test("A deleted note keeps its latest text, and Undo brings that back", arguments: [false, true])
    func aDeletedNoteKeepsItsLatestText(byDeletingFolder: Bool) throws {
        let rig = try Rig("delete\(byDeletingFolder)")
        rig.window.debugSetEditorText("EDITED")

        if byDeletingFolder {
            rig.window.deleteFolder(at: "Work")
        } else {
            rig.window.delete(note: rig.a)
        }
        rig.window.restoreFromTrash(noteID: rig.a.id)

        #expect(rig.window.debugEditorText == "EDITED")
        #expect(try rig.contents()[rig.a.id] == "EDITED")
    }

    @Test("A note that cannot be saved stays open instead of being replaced")
    func aNoteThatCannotBeSavedStaysOpen() throws {
        let rig = try Rig("stay")
        rig.window.debugSetEditorText("EDITED")

        try rig.withUnwritableNoteA {
            rig.window.openNote(withID: rig.b.id)
            #expect(rig.window.debugEditorText == "EDITED")
            #expect(rig.window.state.selectedNoteID == rig.a.id)
            #expect(rig.window.debugEditorModified)
        }

        rig.window.openNote(withID: rig.b.id)
        #expect(try rig.contents()[rig.a.id] == "EDITED")
    }

    @Test("Presenting the window again keeps the text being edited")
    func presentingAgainKeepsTheText() throws {
        let rig = try Rig("present")
        rig.window.present()
        defer { rig.window.window.destroy() }
        rig.window.debugSetEditorText("EDITED")

        rig.window.present()

        #expect(rig.window.debugEditorText == "EDITED")
        #expect(rig.window.debugEditorModified)
    }

    // MARK: - Trash preview

    @Test("Nothing done while previewing a trashed note reaches a regular one")
    func previewingATrashedNoteChangesNoRegularNote() throws {
        let rig = try Rig("trash")
        let window = rig.window
        let first = try rig.trash("TRASHED one")
        let second = try rig.trash("TRASHED two")
        let before = try rig.contents()

        window.previewTrashedNote(first)
        window.saveSelectedNoteNow()
        window.editor.select(range: 0..<7)
        window.performFormattingShortcut(.bold)
        #expect(window.debugEditorText == "TRASHED one")

        window.openFindBar(mode: .replace)
        window.findReplaceBar.query = "TRASHED"
        window.findReplaceBar.replacement = "ZZ"
        window.findReplaceBar.onReplaceAll?()
        window.findReplaceBar.onReplaceOne?()
        #expect(window.debugEditorText == "TRASHED one")

        // Even if something does change the text.
        window.debugSetEditorText("CHANGED")
        window.previewTrashedNote(second)
        window.debugSetEditorText("CHANGED")
        #expect(!window.handleCloseRequest())

        #expect(try rig.contents() == before)
    }

    @Test("Creating a note ends the Trash preview")
    func creatingANoteEndsTheTrashPreview() throws {
        let rig = try Rig("trashcreate")
        rig.window.previewTrashedNote(try rig.trash("TRASHED"))

        rig.window.createNote()

        #expect(rig.window.debugEditorText.isEmpty)
        #expect(rig.window.previewedTrashedNoteID == nil)
        #expect(rig.window.editor.view.editable)
    }

    // MARK: - Closing and quitting

    @Test("The window stays open and asks when the last save fails, until the user discards")
    func theWindowStaysOpenWhenTheLastSaveFails() throws {
        let rig = try Rig("closefail")
        rig.window.debugSetEditorText("EDITED")

        try rig.withUnwritableNoteA {
            #expect(rig.window.handleCloseRequest())
            #expect(rig.window.activeUnsavedChangesDialog != nil)
            #expect(rig.window.debugEditorText == "EDITED")

            rig.window.discardsUnsavedChanges = true
            #expect(!rig.window.handleCloseRequest())

            // Typing again takes the choice back.
            rig.window.debugSetEditorText("EDITED more")
            #expect(rig.window.handleCloseRequest())
        }
    }

    @Test("Quitting saves the notes window and every document window")
    func quittingSavesEveryWindow() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let library = NotesRepository(notesDirectory: temp.appendingPathComponent("library", isDirectory: true))
        let note = try library.createNote(initialContent: "AAA")
        let documents = temp.appendingPathComponent("documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let document = documents.appendingPathComponent("doc.md", isDirectory: false)
        try "DOC".write(to: document, atomically: true, encoding: .utf8)
        let settings = AppSettingsStore(settingsFileURL: temp.appendingPathComponent("settings.json"))
        try settings.save(AppSettings(customNotesDirectoryPath: library.notesDirectoryURL.path(percentEncoded: false)))
        let app = Application(id: "me.spaceinbox.swiftynotes.tests.unsaved.quit")
        try app.register()
        var quitCount = 0
        let controller = AppController(
            stateStore: WorkspaceStateStore(stateFileURL: temp.appendingPathComponent("workspace.json")),
            appSettingsStore: settings,
            allowsWindowPresentation: false,
            quitApplication: { quitCount += 1 },
        )
        controller.activate(app: app)
        controller.openDocuments(at: [document], application: app)
        controller.windowActivityProbe = { _ in true }
        let main = try #require(controller.mainWindow)
        let external = try #require(controller.focusedExternalDocumentWindow)
        main.debugLoadInitialNotes()
        main.debugSetEditorText("AAA edited")
        external.debugSetEditorText("DOC edited")

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: documents.path)
        controller.requestQuit()
        #expect(quitCount == 0)
        #expect(external.debugEditorText == "DOC edited")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: documents.path)

        controller.requestQuit()
        #expect(quitCount == 1)
        #expect(try String(contentsOf: document, encoding: .utf8) == "DOC edited")
        #expect(try library.loadNotes().first { $0.id == note.id }?.content == "AAA edited")
    }

    // MARK: - Document windows

    private func makeDocumentWindow(_ name: String, at fileURL: URL) throws -> ExternalDocumentWindow {
        let app = Application(id: "me.spaceinbox.swiftynotes.tests.unsaved.\(name)")
        try app.register()
        return try ExternalDocumentWindow(
            application: app,
            fileURL: fileURL,
            renderer: MarkdownRenderer(),
            autosave: AutosaveCoordinator(taskScheduler: { _, _ in {} }),
            appSettings: .default,
            importIntoLibrary: { _ in throw CocoaError(.userCancelled) },
        )
    }

    @Test("A document window saves edits on close, asks when it cannot, and leaves an untouched file alone")
    func aDocumentWindowSavesOnlyEditsOnClose() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("doc.md", isDirectory: false)
        try "DOC".write(to: file, atomically: true, encoding: .utf8)

        let edited = try makeDocumentWindow("document.edited", at: file)
        edited.debugSetEditorText("DOC edited")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        #expect(edited.handleCloseRequest())
        #expect(edited.activeUnsavedChangesDialog != nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        #expect(!edited.handleCloseRequest())
        #expect(try String(contentsOf: file, encoding: .utf8) == "DOC edited")

        let untouched = try makeDocumentWindow("document.untouched", at: file)
        try FileManager.default.removeItem(at: file)
        #expect(!untouched.handleCloseRequest())
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: - Changes from another process

    @Test("Saving one note still picks up a change another process made to another")
    func savingOneNotePicksUpAChangeToAnother() throws {
        let rig = try Rig("foreign")
        let other = NotesRepository(notesDirectory: rig.repository.notesDirectoryURL)
        rig.window.debugSetEditorText("EDITED")
        var foreign = rig.b
        foreign.content = "from the CLI"
        _ = try other.save(note: foreign)
        rig.window.pollForExternalChanges()

        rig.window.saveSelectedNoteNow()
        rig.window.openNote(withID: rig.b.id)
        #expect(rig.window.debugEditorText == "from the CLI")
        #expect(!rig.window.handleCloseRequest())

        #expect(try rig.contents() == [rig.a.id: "EDITED", rig.b.id: "from the CLI"])
    }

    @Test("A change to another note is still noticed after creating a note")
    func aForeignChangeIsNoticedAfterCreatingANote() throws {
        let rig = try Rig("foreigncreate")
        var foreign = rig.b
        foreign.content = "from the CLI"
        _ = try NotesRepository(notesDirectory: rig.repository.notesDirectoryURL).save(note: foreign)

        rig.window.createNote()
        rig.window.pollForExternalChanges()

        #expect(rig.window.state.notes.first { $0.id == rig.b.id }?.content == "from the CLI")
        #expect(rig.window.debugNotesCount == 3)
    }

    @Test("Saving follows a note another process moved, and takes back one it deleted", arguments: [false, true])
    func savingFollowsAMovedOrDeletedNote(deleted: Bool) throws {
        let rig = try Rig("moved\(deleted)")
        rig.window.debugSetEditorText("EDITED")
        let other = NotesRepository(notesDirectory: rig.repository.notesDirectoryURL)
        if deleted {
            try other.delete(note: rig.a)
        } else {
            try other.move(note: rig.a, to: "")
        }
        rig.window.pollForExternalChanges()

        rig.window.saveSelectedNoteNow()

        #expect(try rig.contents() == [rig.a.id: "EDITED", rig.b.id: "BBB"])
        #expect(rig.window.state.selectedNote?.folderPath == (deleted ? "Work" : ""))
        #expect(rig.window.debugEditorText == "EDITED")
        #expect(try other.trashedNotes().isEmpty)
        #expect(rig.window.state.trashedNotes.isEmpty)
    }

    @Test("Reloading from disk refreshes the Trash")
    func reloadingRefreshesTheTrash() throws {
        let rig = try Rig("trashreload")
        try NotesRepository(notesDirectory: rig.repository.notesDirectoryURL).delete(note: rig.b)
        rig.window.pollForExternalChanges()
        #expect(rig.window.state.trashedNotes.map(\.id) == [rig.b.id])
    }
}
#endif
