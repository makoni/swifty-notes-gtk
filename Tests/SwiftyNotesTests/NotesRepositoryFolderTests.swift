import Foundation
@testable import SwiftyNotes
import Testing

struct NotesRepositoryFolderTests {
    private static func makeRepository() -> (NotesRepository, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        return (NotesRepository(notesDirectory: directory), directory)
    }

    /// Writes a note + meta.json directly to disk to simulate state the
    /// public API would otherwise reject (e.g. a manually-cloned UUID
    /// directory). Mirrors the on-disk layout the repository expects.
    fileprivate static func writeRawNote(
        at root: URL,
        folder: String,
        id: UUID,
        content: String,
    ) throws {
        let directoryName = id.uuidString.lowercased()
        let noteDirectory = root
            .appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: noteDirectory, withIntermediateDirectories: true)
        try content.write(
            to: noteDirectory.appendingPathComponent("note.md", isDirectory: false),
            atomically: true,
            encoding: .utf8,
        )
        let timestamp = "2026-01-01T00:00:00.000Z"
        let metadata = """
        {
          "schemaVersion" : 1,
          "id" : "\(id.uuidString)",
          "createdAt" : "\(timestamp)",
          "updatedAt" : "\(timestamp)"
        }
        """
        try metadata.write(
            to: noteDirectory.appendingPathComponent("meta.json", isDirectory: false),
            atomically: true,
            encoding: .utf8,
        )
    }

    fileprivate static func readMetaID(directory: URL, folder: String, uuidName: String) throws -> UUID {
        let url = directory
            .appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent(uuidName, isDirectory: true)
            .appendingPathComponent("meta.json", isDirectory: false)
        struct StoredMeta: Decodable { let id: UUID }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(StoredMeta.self, from: data).id
    }

    @Test("loadNotes finds notes nested across folders and reports their folder paths")
    func loadNotesFindsNotesNestedAcrossFoldersAndReportsTheirFolderPaths() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        let root = try repository.createNote(initialContent: "root")
        try repository.createFolder(at: "Work")
        try repository.createFolder(at: "Work/Projects")
        let work = try repository.createNote(initialContent: "work", in: "Work")
        let project = try repository.createNote(initialContent: "project", in: "Work/Projects")

        let notes = try repository.loadNotes().sorted { $0.content < $1.content }
        #expect(notes.count == 3)
        #expect(notes.map(\.id).contains(root.id))
        let folders = Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0.folderPath) })
        #expect(folders[root.id] == "")
        #expect(folders[work.id] == "Work")
        #expect(folders[project.id] == "Work/Projects")
    }

    @Test("listFolders returns every folder including empty ones")
    func listFoldersReturnsEveryFolderIncludingEmptyOnes() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        try repository.createFolder(at: "Work")
        try repository.createFolder(at: "Work/Active")
        try repository.createFolder(at: "Personal")

        let folders = try repository.listFolders()
        #expect(folders == ["Personal", "Work", "Work/Active"])
    }

    @Test("Creating a folder twice fails with alreadyExists")
    func creatingAFolderTwiceFailsWithAlreadyExists() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        try repository.createFolder(at: "Work")
        #expect(throws: NotesRepositoryFolderError.alreadyExists("Work")) {
            try repository.createFolder(at: "Work")
        }
    }

    @Test("Creating a folder with empty or invalid name throws invalidName")
    func creatingAFolderWithEmptyOrInvalidNameThrowsInvalidName() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(throws: NotesRepositoryFolderError.invalidName("")) {
            try repository.createFolder(at: "")
        }
        #expect(throws: NotesRepositoryFolderError.self) {
            try repository.createFolder(at: "Work/../Hack")
        }
    }

    @Test("renameFolder moves the directory and keeps notes loadable")
    func renameFolderMovesTheDirectoryAndKeepsNotesLoadable() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        try repository.createFolder(at: "Old")
        let note = try repository.createNote(initialContent: "x", in: "Old")

        try repository.renameFolder(at: "Old", to: "New")
        let notes = try repository.loadNotes()
        #expect(notes.first?.id == note.id)
        #expect(notes.first?.folderPath == "New")
    }

    @Test("renameFolder rejects a name that conflicts with an existing sibling")
    func renameFolderRejectsANameThatConflictsWithAnExistingSibling() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        try repository.createFolder(at: "A")
        try repository.createFolder(at: "B")

        #expect(throws: NotesRepositoryFolderError.alreadyExists("B")) {
            try repository.renameFolder(at: "A", to: "B")
        }
    }

    @Test("deleteFolderRecursively soft-deletes nested notes into Trash and removes folder structure")
    func deleteFolderRecursivelySoftDeletesNestedNotesIntoTrashAndRemovesFolderStructure() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        try repository.createFolder(at: "Top")
        try repository.createFolder(at: "Top/Inner")
        let topNote = try repository.createNote(initialContent: "x", in: "Top")
        let innerNote = try repository.createNote(initialContent: "y", in: "Top/Inner")
        let outsider = try repository.createNote(initialContent: "outside")

        try repository.deleteFolderRecursively(at: "Top")
        let remaining = try repository.loadNotes()
        #expect(remaining.count == 1)
        #expect(remaining.first?.id == outsider.id)
        #expect(try repository.listFolders().isEmpty)

        // Both nested notes land in Trash with originalFolderPath
        // pointing at where they came from, so a restore puts them
        // back in the same sub-folder (recreated on demand).
        let trashed = try repository.trashedNotes()
        #expect(trashed.count == 2)
        let topTrashed = trashed.first { $0.id == topNote.id }
        let innerTrashed = trashed.first { $0.id == innerNote.id }
        #expect(topTrashed?.originalFolderPath == "Top")
        #expect(innerTrashed?.originalFolderPath == "Top/Inner")
    }

    @Test("deleteFolderRecursively followed by restore puts nested notes back in their original folders")
    func deleteFolderRecursivelyFollowedByRestorePutsNestedNotesBackInTheirOriginalFolders() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        try repository.createFolder(at: "Top")
        try repository.createFolder(at: "Top/Inner")
        let topNote = try repository.createNote(initialContent: "x", in: "Top")
        let innerNote = try repository.createNote(initialContent: "y", in: "Top/Inner")

        try repository.deleteFolderRecursively(at: "Top")
        try repository.restore(noteWithID: topNote.id)
        try repository.restore(noteWithID: innerNote.id)

        let restored = try repository.loadNotes()
        #expect(restored.count == 2)
        #expect(restored.first { $0.id == topNote.id }?.folderPath == "Top")
        #expect(restored.first { $0.id == innerNote.id }?.folderPath == "Top/Inner")
        let folders = Set(try repository.listFolders())
        #expect(folders.contains("Top"))
        #expect(folders.contains("Top/Inner"))
    }

    @Test("Move note relocates it on disk and preserves its identity")
    func moveNoteRelocatesItOnDiskAndPreservesItsIdentity() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        try repository.createFolder(at: "Inbox")
        let note = try repository.createNote(initialContent: "hi")

        let moved = try repository.move(note: note, to: "Inbox")
        #expect(moved.id == note.id)
        #expect(moved.folderPath == "Inbox")

        let onDisk = try repository.loadNotes().first
        #expect(onDisk?.folderPath == "Inbox")
    }

    @Test("Move folder rejects placing it inside its own descendant")
    func moveFolderRejectsPlacingItInsideItsOwnDescendant() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        try repository.createFolder(at: "Outer")
        try repository.createFolder(at: "Outer/Inner")

        #expect(throws: NotesRepositoryFolderError.wouldNestInsideSelf(source: "Outer", destination: "Outer/Inner")) {
            try repository.moveFolder(at: "Outer", to: "Outer/Inner")
        }
    }

    @Test("moveFolder relocates folder under a new parent")
    func moveFolderRelocatesFolderUnderANewParent() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        try repository.createFolder(at: "A")
        try repository.createFolder(at: "B")
        let note = try repository.createNote(initialContent: "n", in: "A")

        try repository.moveFolder(at: "A", to: "B")
        let folders = try repository.listFolders()
        #expect(folders.contains("B/A"))
        #expect(!folders.contains("A"))

        let loaded = try repository.loadNotes()
        #expect(loaded.first?.id == note.id)
        #expect(loaded.first?.folderPath == "B/A")
    }

    @Test("Creating a note in a missing folder throws notFound")
    func creatingANoteInAMissingFolderThrowsNotFound() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(throws: NotesRepositoryFolderError.notFound("Ghost")) {
            _ = try repository.createNote(initialContent: "x", in: "Ghost")
        }
    }

    @Test("directorySnapshot filename includes the folder path so cross folder collisions are visible")
    func directorySnapshotFilenameIncludesTheFolderPathSoCrossFolderCollisionsAreVisible() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        _ = try repository.createNote(initialContent: "root")
        try repository.createFolder(at: "Inbox")
        _ = try repository.createNote(initialContent: "deep", in: "Inbox")

        let snapshot = try repository.directorySnapshot()
        #expect(snapshot.entries.count == 2)
        #expect(snapshot.entries.contains { $0.filename.hasPrefix("Inbox/") })
        #expect(snapshot.entries.contains { !$0.filename.contains("/") })
    }

    @Test("createFolder rejects a path that traverses an existing note directory")
    func createFolderRejectsAPathThatTraversesAnExistingNoteDirectory() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        try repository.createFolder(at: "Work")
        let note = try repository.createNote(initialContent: "x", in: "Work")
        let noteDirectoryName = (note.filename as NSString).deletingLastPathComponent

        // Trying to create a subfolder inside the note's UUID directory must
        // fail — placing anything under <folder>/<UUID>/ produces orphan
        // content the walker never finds because the walker stops at any
        // directory that contains a note.md.
        let target = "Work/\(noteDirectoryName)/Sub"
        #expect(throws: NotesRepositoryFolderError.self) {
            try repository.createFolder(at: target)
        }
    }

    @Test("Move note rejects a destination folder that is itself a note directory")
    func moveNoteRejectsADestinationFolderThatIsItselfANoteDirectory() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        try repository.createFolder(at: "Work")
        let host = try repository.createNote(initialContent: "host", in: "Work")
        let stranger = try repository.createNote(initialContent: "stranger", in: "Work")
        let hostDirectoryName = (host.filename as NSString).deletingLastPathComponent
        let noteDirectoryPath = "Work/\(hostDirectoryName)"

        #expect(throws: NotesRepositoryFolderError.self) {
            _ = try repository.move(note: stranger, to: noteDirectoryPath)
        }
    }

    @Test("createNote rejects a folder path that lives inside an existing note directory")
    func createNoteRejectsAFolderPathThatLivesInsideAnExistingNoteDirectory() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        try repository.createFolder(at: "Work")
        let host = try repository.createNote(initialContent: "host", in: "Work")
        let hostDirectoryName = (host.filename as NSString).deletingLastPathComponent

        // Pre-create the rogue subfolder on disk (simulating a manual mkdir
        // or a CLI bypass) so ensureFolderExists passes and we exercise the
        // ancestor-check path.
        let rogue = directory
            .appendingPathComponent("Work", isDirectory: true)
            .appendingPathComponent(hostDirectoryName, isDirectory: true)
            .appendingPathComponent("Sub", isDirectory: true)
        try FileManager.default.createDirectory(at: rogue, withIntermediateDirectories: true)

        #expect(throws: NotesRepositoryFolderError.self) {
            _ = try repository.createNote(initialContent: "stranger", in: "Work/\(hostDirectoryName)/Sub")
        }
    }

    @Test("loadNotes assigns a fresh UUID to a duplicate id and rewrites its meta json")
    func loadNotesAssignsAFreshUUIDToADuplicateIdAndRewritesIts() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        try repository.createFolder(at: "First")
        try repository.createFolder(at: "Second")

        let sharedID = UUID()
        try Self.writeRawNote(at: directory, folder: "First", id: sharedID, content: "first body")
        try Self.writeRawNote(at: directory, folder: "Second", id: sharedID, content: "second body")

        let notes = try repository.loadNotes()
        #expect(notes.count == 2)
        let ids = Set(notes.map(\.id))
        #expect(ids.count == 2, "Duplicate ids should have been resolved into two distinct ids")
        #expect(ids.contains(sharedID), "First-encountered note should keep the original id")

        // The losing note's meta.json must reflect the new id on disk so
        // the next load doesn't immediately re-collide.
        let firstMetaID = try Self.readMetaID(directory: directory, folder: "First", uuidName: sharedID.uuidString.lowercased())
        let secondMetaID = try Self.readMetaID(directory: directory, folder: "Second", uuidName: sharedID.uuidString.lowercased())
        #expect(firstMetaID != secondMetaID)
        #expect([firstMetaID, secondMetaID].contains(sharedID))
    }

    @Test("loadNotes is stable on reload after a duplicate id has been resolved")
    func loadNotesIsStableOnReloadAfterADuplicateIdHasBeenResolved() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        try repository.createFolder(at: "First")
        try repository.createFolder(at: "Second")
        let sharedID = UUID()
        try Self.writeRawNote(at: directory, folder: "First", id: sharedID, content: "x")
        try Self.writeRawNote(at: directory, folder: "Second", id: sharedID, content: "y")

        let firstPass = try repository.loadNotes().map(\.id).sorted { $0.uuidString < $1.uuidString }
        let secondPass = try repository.loadNotes().map(\.id).sorted { $0.uuidString < $1.uuidString }
        #expect(firstPass == secondPass)
    }

    @Test("Validation rejects names containing path separators")
    func validationRejectsNamesContainingPathSeparators() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }

        try repository.createFolder(at: "Source")
        #expect(throws: NotesRepositoryFolderError.self) {
            try repository.renameFolder(at: "Source", to: "evil/name")
        }
    }

    @Test("Deleting, renaming and moving refuse paths that are not folders of the library", arguments: [
        "..", ".", ".trash", "Work/..", "Work/../..", "link", "NOTE",
    ])
    func folderOperationsRefusePathsThatAreNotFolders(path: String) throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = parent.appendingPathComponent("notes", isDirectory: true)
        let outside = parent.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try "keep".write(to: outside.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        let repository = NotesRepository(notesDirectory: directory)
        try repository.createFolder(at: "Work")
        let note = try repository.createNote(initialContent: "# Note")
        try repository.moveToTrash(note: try repository.createNote(initialContent: "# Trashed"))
        try FileManager.default.createSymbolicLink(
            at: directory.appendingPathComponent("link", isDirectory: false),
            withDestinationURL: outside,
        )
        let path = path == "NOTE" ? note.stableID : path

        #expect(throws: NotesRepositoryFolderError.self) { try repository.deleteFolderRecursively(at: path) }
        #expect(throws: NotesRepositoryFolderError.self) { try repository.renameFolder(at: path, to: "Other") }
        #expect(throws: NotesRepositoryFolderError.self) { try repository.moveFolder(at: path, to: "Work") }
        #expect(throws: NotesRepositoryFolderError.self) { try repository.moveFolder(at: "Work", to: path) }

        #expect(try repository.loadNotes().map(\.id) == [note.id])
        #expect(try repository.trashedNotes().count == 1)
        #expect(try repository.listFolders() == ["Work"])
        #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("file.txt").path))
    }

    @Test("Folder names with a leading dot are rejected, because hidden folders are not listed")
    func folderNamesWithALeadingDotAreRejected() throws {
        let (repository, directory) = Self.makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }
        try repository.createFolder(at: "Work")

        #expect(throws: NotesRepositoryFolderError.self) { try repository.createFolder(at: ".Work") }
        #expect(throws: NotesRepositoryFolderError.self) { try repository.createFolder(at: "Work/.Sub") }
        #expect(throws: NotesRepositoryFolderError.self) { try repository.renameFolder(at: "Work", to: ".Work") }
    }
}
