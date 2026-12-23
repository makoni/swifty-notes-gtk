import Adwaita
import Foundation

/// Drag-and-drop payload of a sidebar row, encoded as text for
/// `DragSource.setRowPayload(_:)`. The `swiftynotes/` prefix tells it from
/// the heading ID of an outline row.
enum SidebarDragPayload {
    case note(UUID)
    case folder(path: String)

    var encoded: String {
        switch self {
        case let .note(id):
            "swiftynotes/note/\(id.uuidString.lowercased())"
        case let .folder(path):
            "swiftynotes/folder/\(path)"
        }
    }

    static func parse(_ raw: String) -> SidebarDragPayload? {
        let notePrefix = "swiftynotes/note/"
        let folderPrefix = "swiftynotes/folder/"
        if raw.hasPrefix(notePrefix) {
            let suffix = String(raw.dropFirst(notePrefix.count))
            return UUID(uuidString: suffix).map { .note($0) }
        }
        if raw.hasPrefix(folderPrefix) {
            let path = String(raw.dropFirst(folderPrefix.count))
            return .folder(path: path)
        }
        return nil
    }
}

@MainActor
extension MainWindow {
    /// Wires drag-source + drop-target controllers onto every visible row
    /// based on the items currently rendered in the sidebar. Called from
    /// ``refreshSidebar`` so attachments rebind on every render.
    func attachSidebarDnD() {
        for (index, item) in sidebar.renderedItems.enumerated() {
            guard let row = sidebar.list.rowAt(index) else { continue }

            // Trash header / trashed-note rows aren't part of the
            // user's draggable tree — they live in their own pseudo
            // section and the right-click menu handles their actions.
            let payload: SidebarDragPayload
            switch item {
            case let .note(noteItem):
                payload = .note(noteItem.note.id)
            case let .folder(folder):
                payload = .folder(path: folder.path)
            case .trashHeader, .trashedNote:
                continue
            }
            // The original sidebar fix (7e598e9) gated this with
            // `#if !os(macOS)` because GtkDragSource on Quartz was
            // eating the first click on every row (the disambiguator
            // never resolved press → click on the first try). We've
            // since rebuilt the row click pipeline to:
            //
            //   1. claim the sequence on press in CAPTURE phase, so
            //      Quartz's drag-disambiguator can't grab it;
            //   2. fire on release (or via a watchdog timer if the
            //      release was dropped on a fast click); and
            //   3. install a parallel `EventControllerMotion` that
            //      hands the sequence back to DragSource the moment
            //      cursor motion exceeds the drag threshold (see
            //      `MainWindowNotes` sidebar-row gesture setup).
            //
            // With that coordination in place, attaching a
            // DragSource is safe on macOS again — click and drag
            // coexist and the user can drop a note onto another
            // folder.
            attachDragSource(to: row, payload: payload)

            switch item {
            case let .folder(folder):
                attachDropTarget(to: row, destinationFolder: folder.path, expandsOnHover: true)
            case let .note(noteItem):
                // Next to a note is in its folder. Without a target of its
                // own, the row leaves the drop to the list, which takes it
                // to the root.
                attachDropTarget(to: row, destinationFolder: noteItem.note.folderPath, expandsOnHover: false)
            case .trashHeader, .trashedNote:
                break
            }
        }
        attachRootDropTargetIfNeeded()
    }

    @discardableResult
    func attachDragSource(to row: ListBoxRow, payload: SidebarDragPayload) -> DragSource {
        let source = DragSource()
        source.actions = GDK_ACTION_MOVE
        source.setRowPayload(payload.encoded)
        row.addController(source)
        return source
    }

    private func attachDropTarget(to row: ListBoxRow, destinationFolder: String, expandsOnHover: Bool) {
        let target = DropTarget.forRowPayload()
        target.preload = true
        target.onEnter(preferredAction: { [weak self] _, _ in
            if expandsOnHover { self?.scheduleHoverExpand(folder: destinationFolder) }
            return GDK_ACTION_MOVE
        })
        target.onLeave { [weak self] in
            self?.cancelHoverExpand(folder: destinationFolder)
        }
        target.onDrop { [weak self] text in
            guard let self,
                  let raw = text,
                  let payload = SidebarDragPayload.parse(raw)
            else { return false }
            cancelHoverExpand(folder: destinationFolder)
            return acceptSidebarDrop(payload: payload, into: destinationFolder)
        }
        row.addController(target)
    }

    private func attachRootDropTargetIfNeeded() {
        // The ListBox widget itself catches drops that miss every row,
        // routing them to the root ("") folder. It outlives its rows, so one
        // target serves every render.
        guard !hasRootDropTarget else { return }
        hasRootDropTarget = true
        let target = DropTarget.forRowPayload()
        target.preload = true
        target.onDrop { [weak self] text in
            guard let self,
                  let raw = text,
                  let payload = SidebarDragPayload.parse(raw)
            else { return false }
            return acceptSidebarDrop(payload: payload, into: "")
        }
        sidebar.list.addController(target)
    }

    /// Validates the drop and, if valid, schedules the move on the next
    /// idle tick. Running the move synchronously inside the drop handler
    /// tears the source row down before GTK's drag gesture finishes its
    /// release transition, which leaves rows stuck in GTK_STATE_FLAG_ACTIVE
    /// and produces a "Broken accounting of active state" warning cascade.
    private func acceptSidebarDrop(payload: SidebarDragPayload, into folderPath: String) -> Bool {
        switch payload {
        case let .note(uuid):
            guard let note = state.notes.first(where: { $0.id == uuid }) else { return false }
            if note.folderPath == folderPath { return false }
            MainContext.idle { [weak self] in
                self?.moveNote(note, to: folderPath)
            }
            return true
        case let .folder(sourcePath):
            if sourcePath == folderPath { return false }
            if NotesRepository.isPath(folderPath, descendantOf: sourcePath) { return false }
            // Reject when the drop target is already the source's parent —
            // moving Work into "" when Work is already at root is a no-op.
            if NotesRepository.parentFolderPath(of: sourcePath) == folderPath { return false }
            MainContext.idle { [weak self] in
                self?.moveDraggedFolder(sourcePath: sourcePath, into: folderPath)
            }
            return true
        }
    }

    func moveDraggedFolder(sourcePath: String, into newParent: String) {
        guard savePendingEdits() else { return }
        do {
            try repository.moveFolder(at: sourcePath, to: newParent)
            let notes = try repository.loadNotes()
            state.setNotes(notes)
            let lastComponent = (sourcePath as NSString).lastPathComponent
            let newPath = newParent.isEmpty ? lastComponent : "\(newParent)/\(lastComponent)"
            state.moveExpandedFolders(from: sourcePath, to: newPath)
            refreshFolderList()
            if !newParent.isEmpty {
                state.setFolderExpanded(newParent, expanded: true)
            }
            refreshSidebar()
            refreshDirectorySnapshot()
            persistWorkspaceState()
            toastOverlay.showPlainToast("Folder moved".localized)
        } catch {
            presentError(
                heading: "Could not move folder".localized,
                body: error.localizedDescription,
            )
        }
    }

    private func scheduleHoverExpand(folder: String) {
        guard !state.expandedFolders.contains(folder) else { return }
        cancelHoverExpand(folder: nil)
        sidebarHoverExpandFolder = folder
        sidebarHoverExpandTimer = MainContext.timeout(intervalMs: 500) { [weak self] in
            guard let self, sidebarHoverExpandFolder == folder else { return false }
            state.setFolderExpanded(folder, expanded: true)
            refreshSidebar()
            sidebarHoverExpandTimer = nil
            sidebarHoverExpandFolder = nil
            return false
        }
    }

    private func cancelHoverExpand(folder: String?) {
        if let folder, sidebarHoverExpandFolder != folder { return }
        if let id = sidebarHoverExpandTimer {
            MainContext.cancel(sourceId: id)
        }
        sidebarHoverExpandTimer = nil
        sidebarHoverExpandFolder = nil
    }
}
