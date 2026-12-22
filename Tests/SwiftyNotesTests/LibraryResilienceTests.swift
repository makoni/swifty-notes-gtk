#if !os(macOS)
import Adwaita
import Foundation
@testable import SwiftyNotes
import Testing

private extension Note {
    func updatingContent(_ content: String) -> Note {
        var copy = self
        copy.content = content
        return copy
    }
}

/// What is in the notes folder stays there, and stays reachable, when some of
/// it is damaged, missing, or handled by another process.
struct LibraryResilienceTests {
    private final class Library {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var directory: URL { root.appendingPathComponent("library", isDirectory: true) }
        let repository: NotesRepository

        init() throws {
            repository = NotesRepository(notesDirectory: root.appendingPathComponent("library", isDirectory: true))
            try repository.ensureNotesDirectory()
        }

        deinit {
            _ = try? FileManager.default.removeItem(at: root)
        }

        func cli(_ arguments: String...) throws -> NotesCLIExecutionResult {
            try #require(NotesCLI.runIfRequested(
                arguments: ["cli"] + arguments + ["--notes-dir", directory.path(percentEncoded: false)],
            ))
        }

        func write(_ data: Data, at path: String) throws {
            let url = directory.appendingPathComponent(path, isDirectory: false)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
    }

    // MARK: - Unused images (#84)

    @Test("A command leaves the images that the running app may still bring back")
    func commandLineKeepsUnlinkedImages() throws {
        let library = try Library()
        let note = try library.repository.createNote(initialContent: "text")
        let path = try library.repository.importImageAsset(data: Data([1, 2, 3]), baseName: "pic", fileExtension: "png", for: note)
        let image = library.repository.noteDirectoryURL(for: note).appendingPathComponent(path).path(percentEncoded: false)
        _ = try library.repository.save(note: note.updatingContent("![](\(path))"))
        _ = try library.repository.save(note: note.updatingContent("no link"))
        #expect(FileManager.default.fileExists(atPath: image))

        #expect(try library.cli("list").exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: image))
        // Starting the app still cleans up.
        _ = try NotesRepository(notesDirectory: library.directory).loadNotes()
        #expect(!FileManager.default.fileExists(atPath: image))
    }

    // MARK: - Unreadable notes (#88)

    @Test("Damaged notes are named, and the others still load")
    func damagedNotesDoNotHideTheOthers() throws {
        let library = try Library()
        let good = try library.repository.createNote(initialContent: "good")
        let id = UUID().uuidString.lowercased()
        try library.write(Data("# text".utf8), at: "\(id)/note.md")
        try library.write(Data(), at: "\(id)/meta.json")
        try library.write(Data([0xFF, 0xFE, 0x00]), at: "Work/binary/note.md")

        let repository = NotesRepository(notesDirectory: library.directory)
        #expect(try repository.loadNotes().map(\.id) == [good.id])
        #expect(Set(repository.unreadableNotes.map(\.path)) == [id, "Work/binary"])

        let result = try library.cli("list")
        #expect(result.exitCode == 0)
        #expect(result.stdout.contains(good.id.uuidString.lowercased()))
        #expect(result.stderr.contains(id))
        #expect(result.stderr.contains("Work/binary"))
        // Nothing was changed on disk.
        #expect(try Data(contentsOf: library.directory.appendingPathComponent("\(id)/meta.json")).isEmpty)
    }

    @Test("Deleting a folder with an unreadable note leaves all of it in place")
    func folderWithUnreadableNoteIsNotHalfDeleted() throws {
        let library = try Library()
        try library.repository.createFolder(at: "Work")
        let good = try library.repository.createNote(initialContent: "good", in: "Work")
        try library.write(Data([0xFF, 0xFE, 0x00]), at: "Work/binary/note.md")

        #expect(throws: (any Error).self) { try library.repository.deleteFolderRecursively(at: "Work") }
        #expect(try library.repository.loadNotes().map(\.id) == [good.id])
    }

    @Test("The app reports a damaged note once, and does not repeat it on every poll") @MainActor
    func appReportsDamagedNoteOnce() throws {
        let library = try Library()
        _ = try library.repository.createNote(initialContent: "good")
        let window = try Self.makeWindow("damaged", library: library)
        window.debugLoadInitialNotes()
        #expect(window.debugLastError == nil)

        try library.write(Data([0xFF, 0xFE, 0x00]), at: "broken/note.md")
        window.debugPollForExternalChanges()
        #expect(window.debugLastError?.body.contains("broken") == true)
        #expect(window.debugNotesCount == 1)

        window.debugLastError = nil
        window.debugPollForExternalChanges()
        window.reloadFromDisk(announce: false)
        #expect(window.debugLastError == nil)
    }

    // MARK: - A folder that is away (#89)

    @Test("The notes folder setting survives a missing drive, and the folder can be chosen again") @MainActor
    func missingNotesFolderIsNotForgotten() throws {
        let library = try Library()
        let away = library.root.appendingPathComponent("drive/notes", isDirectory: true)
        let note = try NotesRepository(notesDirectory: away).createNote(initialContent: "on the drive")
        let unmounted = library.root.appendingPathComponent("unmounted", isDirectory: true)
        let drive = library.root.appendingPathComponent("drive", isDirectory: true)
        try FileManager.default.moveItem(at: drive, to: unmounted)

        let store = AppSettingsStore(settingsFileURL: library.root.appendingPathComponent("settings.json"))
        let settings = AppSettings(customNotesDirectoryPath: away.path(percentEncoded: false))
        try store.save(settings)
        let standIn = try library.repository.createNote(initialContent: "stand-in")
        let window = try Self.makeWindow("drive", library: library, store: store, settings: settings)
        window.debugLoadInitialNotes()

        // Another preference changes meanwhile.
        try window.debugUpdateAppSettings(AppSettings(customNotesDirectoryPath: settings.customNotesDirectoryPath, editorFontSize: 21))
        #expect(try store.load().customNotesDirectoryPath == settings.customNotesDirectoryPath)
        #expect(try store.load().editorFontSize == 21)
        #expect(window.state.selectedNote?.id == standIn.id)

        try FileManager.default.moveItem(at: unmounted, to: drive)
        try window.debugChangeNotesDirectory(to: away)
        #expect(window.state.notes.map(\.id) == [note.id])
        #expect(try library.repository.loadNotes().map(\.id) == [standIn.id])
    }

    @Test("Starting without the configured folder does not erase the setting") @MainActor
    func launchKeepsMissingFolderSetting() throws {
        let library = try Library()
        let store = AppSettingsStore(settingsFileURL: library.root.appendingPathComponent("settings.json"))
        let missing = library.root.appendingPathComponent("drive/notes").path(percentEncoded: false)
        try store.save(AppSettings(customNotesDirectoryPath: missing))
        let app = Application(id: "me.spaceinbox.swiftynotes.tests.resilience.launch")
        try app.register()
        let controller = AppController(
            stateStore: WorkspaceStateStore(stateFileURL: library.root.appendingPathComponent("workspace.json")),
            appSettingsStore: store,
            allowsWindowPresentation: false,
        )
        controller.activate(app: app)
        #expect(controller.mainWindow != nil)
        #expect(try store.load().customNotesDirectoryPath == missing)
        #expect(!FileManager.default.fileExists(atPath: missing))
    }

    // MARK: - Export (#90)

    @Test("An export that has to ask first changes nothing")
    func exportAsksBeforeWriting() throws {
        let library = try Library()
        let note = try library.repository.createNote(initialContent: "text")
        let path = try library.repository.importImageAsset(data: Data([1]), baseName: "pic", fileExtension: "png", for: note)
        let linked = try library.repository.save(note: note.updatingContent("![](\(path))"))
        let destination = library.root.appendingPathComponent("export/n.md", isDirectory: false)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent().appendingPathComponent("assets"),
            withIntermediateDirectories: true,
        )
        try Data("old".utf8).write(to: destination)

        #expect(throws: NoteExportError.self) { try library.repository.export(note: linked, to: destination, assetsCollision: .fail) }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "old")
    }

    // MARK: - Notes put there by hand (#91)

    @Test("A note folder without metadata has the same ID on every load")
    func handMadeNoteKeepsItsID() throws {
        let library = try Library()
        try library.write(Data("# Mine".utf8), at: "my-note/note.md")
        try library.write(Data("# Other".utf8), at: "other/note.md")
        func ids() throws -> [String: UUID] {
            let notes = try NotesRepository(notesDirectory: library.directory).loadNotes()
            return Dictionary(uniqueKeysWithValues: notes.map { ($0.title, $0.id) })
        }
        let first = try ids()
        #expect(first.count == 2)
        #expect(try ids() == first)
        let id = try #require(first["Mine"]).uuidString.lowercased()
        #expect(try library.cli("get", id).stdout.contains("Mine"))
    }

    // MARK: - Files outside the library (#93)

    @Test("Saving through a symlink writes the real file and keeps its permissions")
    func savingThroughSymlink() throws {
        let library = try Library()
        let real = library.root.appendingPathComponent("real.md", isDirectory: false)
        let link = library.root.appendingPathComponent("link.md", isDirectory: false)
        try Data("old".utf8).write(to: real)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: real.path)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "real.md")

        let saved = try ExternalMarkdownDocumentStore.save(content: "new", to: link)
        #expect(saved.url.lastPathComponent == "link.md")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "real.md")
        #expect(try String(contentsOf: real, encoding: .utf8) == "new")
        #expect(try FileManager.default.attributesOfItem(atPath: real.path)[.posixPermissions] as? Int == 0o600)
    }

    @Test("A read-only file is not replaced")
    func readOnlyFileIsNotReplaced() throws {
        let library = try Library()
        let file = library.root.appendingPathComponent("locked.md", isDirectory: false)
        try Data("old".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        #expect(throws: (any Error).self) { try ExternalMarkdownDocumentStore.save(content: "new", to: file) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "old")
    }

    // MARK: - An empty library (#141)

    @Test("Text typed with no note in the library becomes a note") @MainActor
    func typingWithoutNotesCreatesOne() throws {
        let library = try Library()
        let window = try Self.makeWindow("typing", library: library)
        #expect(window.state.selectedNote == nil)
        window.editor.buffer.insertAtCursor("h")
        window.editor.buffer.insertAtCursor("i")
        window.createNote()
        #expect(try library.repository.loadNotes().map(\.content).contains("hi"))
        #expect(window.debugNotesCount == 2)
    }

    @MainActor
    private static func makeWindow(
        _ name: String,
        library: Library,
        store: AppSettingsStore? = nil,
        settings: AppSettings = .default,
    ) throws -> MainWindow {
        let app = Application(id: "me.spaceinbox.swiftynotes.tests.resilience.\(name)")
        try app.register()
        return MainWindow(
            application: app,
            state: AppState(),
            stateStore: WorkspaceStateStore(stateFileURL: library.root.appendingPathComponent("workspace.json")),
            repository: library.repository,
            renderer: MarkdownRenderer(),
            autosave: AutosaveCoordinator(taskScheduler: { _, _ in {} }),
            appSettingsStore: store ?? AppSettingsStore(settingsFileURL: library.root.appendingPathComponent("own-settings.json")),
            appSettings: settings,
        )
    }
}
#endif
