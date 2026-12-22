import Adwaita
import Foundation

@MainActor
extension MainWindow {
    func setSortMode(_ sortMode: NotesSortMode) {
        state.setSortMode(sortMode)
        refreshSidebar()
        persistWorkspaceState()
        toastOverlay.dismissAll()
        toastOverlay.showPlainToast(sortMode.sortingMessage)
    }

    func focusSearch() {
        _ = sidebar.searchEntry.grabFocus()
    }

    func clearSearchIfNeeded() {
        guard !state.searchQuery.isEmpty else { return }
        state.setSearchQuery("")
        sidebar.searchEntry.text = ""
    }

    func updateHeaderSubtitle() {
        guard let selected = state.selectedNote else {
            headerTitle.subtitle = "Markdown notes".localized
            return
        }
        let wordCount = editor.buffer.text.split(whereSeparator: \.isWhitespace).count
        let saveState = editor.buffer.modified ? "Unsaved changes".localized : "Saved".localized
        let wordLabel = String(format: nlocalized("%d word", "%d words", count: UInt(wordCount)), wordCount)
        let separator = " • "
        // A window subtitle cannot draw formulas; they read as plain text.
        headerTitle.subtitle = MathInlineText.readable(selected.title) + separator + saveState + separator + wordLabel
    }

    func saveSelectedNoteNow() {
        saveCurrentEditedNote(announceSuccess: true)
        autosave.cancel()
    }

    /// Invoked from the preview when the user clicks a task-list
    /// checkbox glyph (`☐` / `☑`). Flips the corresponding `[ ]`
    /// ↔ `[x]` in the editor buffer and persists the change.
    /// `taskIndex` is the 0-based document-order index the renderer
    /// stamped on each task item.
    func handleTaskCheckboxToggle(at taskIndex: Int) {
        // Trash-preview keeps `state.selectedNoteID` pinned to the
        // previously-active regular note, so a checkbox click in the
        // preview of a trashed note would otherwise rewrite the
        // visible buffer (which holds the trashed note's content)
        // and save it back into the regular note's file.
        guard previewedTrashedNoteID == nil else { return }
        guard state.selectedNote != nil else { return }
        let original = editor.buffer.text
        let toggled = TaskListToggle.toggle(in: original, atTaskIndex: taskIndex)
        guard toggled != original else { return }
        suppressEditorChange = true
        editor.replaceTextUndoably(toggled)
        suppressEditorChange = false
        editor.buffer.modified = true
        saveCurrentEditedNote(announceSuccess: false)
        autosave.cancel()
    }

    /// The selected note with the text in the editor, or `nil` when the editor
    /// does not show that note: while a trashed one is previewed, the buffer
    /// holds its text and `selectedNoteID` still names the regular note.
    func currentEditedNoteSnapshot() -> Note? {
        guard previewedTrashedNoteID == nil else { return nil }
        guard var selected = state.selectedNote else { return nil }
        selected.content = editor.buffer.text
        return selected
    }

    func shouldRefreshSidebarDuringEditing(previousTitle: String?, updatedNote: Note) -> Bool {
        !state.searchQuery.isEmpty || previousTitle != updatedNote.title
    }

    /// Saves the edited note now if it has changes autosave has not written.
    ///
    /// Call this before anything that replaces the editor's text or reloads
    /// notes from disk, and stop when it returns `false`: the text exists only
    /// in the editor then.
    func savePendingEdits() -> Bool {
        autosave.cancel()
        guard editor.buffer.modified else { return true }
        return saveCurrentEditedNote(announceSuccess: false)
    }

    /// Returns `false` when there was something to save and it failed.
    @discardableResult
    func saveCurrentEditedNote(announceSuccess: Bool) -> Bool {
        guard let noteToSave = currentEditedNoteSnapshot() else { return createNoteFromTypedText() }
        state.upsert(noteToSave)
        refreshSidebar()
        refreshPreview()
        do {
            let savedNote = try repository.save(note: noteToSave)
            handleSaveSuccess(savedNote, announceSuccess: announceSuccess)
            return true
        } catch {
            handleSaveFailure(error)
            return false
        }
    }

    /// Text typed while the library has no note to put it in becomes a note.
    /// Returns `false` when there was such text and saving it failed.
    @discardableResult
    func createNoteFromTypedText() -> Bool {
        let text = editor.buffer.text
        guard previewedTrashedNoteID == nil, state.selectedNote == nil, editor.buffer.modified, !text.isEmpty else { return true }
        do {
            let note = try repository.createNote(initialContent: text)
            state.upsert(note)
            // Its text is in the editor already, with the history of typing it.
            editorNoteID = note.id
            handleSaveSuccess(note, announceSuccess: false)
            updateActionAvailability()
            saveNoteButton.visible = true
            deleteNoteButton.visible = true
            persistWorkspaceState()
            return true
        } catch {
            handleSaveFailure(error)
            return false
        }
    }

    func handleSaveSuccess(_ savedNote: Note, announceSuccess: Bool) {
        state.upsert(savedNote)
        lastSaveError = nil
        editor.buffer.modified = false
        refreshDirectorySnapshot(afterWriting: savedNote)
        if !savedNote.folderPath.isEmpty, !state.folders.contains(savedNote.folderPath) {
            refreshFolderList()
        }
        // Saving takes a note deleted by another process back out of the Trash.
        if state.trashedNotes.contains(where: { $0.id == savedNote.id }), let trashed = try? repository.trashedNotes() {
            state.setTrashedNotes(trashed)
        }
        refreshSidebar()
        refreshPreview()
        updateHeaderSubtitle()
        if announceSuccess {
            toastOverlay.showPlainToast("Note saved".localized)
        }
        applyDeferredExternalReloadIfPossible()
    }

    func handleSaveFailure(_ error: Error) {
        lastSaveError = error
        toastOverlay.showPlainToast(String(format: "Could not save note: %@".localized, error.localizedDescription))
        updateHeaderSubtitle()
    }

    func presentRenameDialogForSelectedNote() {
        guard let selected = state.selectedNote else { return }

        let entry = Entry()
        entry.placeholderText = "Title".localized
        entry.text = selected.title
        entry.activatesDefault = true

        let dialog = AlertDialog(
            heading: "Rename note".localized,
            body: "The note title is derived from the first meaningful line.".localized,
        )
        dialog.extraChild = entry
        dialog.addResponse("cancel", label: "Cancel".localized)
        dialog.addResponse("rename", label: "Rename".localized)
        dialog.defaultResponse = "rename"
        dialog.closeResponse = "cancel"
        dialog.setResponseAppearance("rename", appearance: .suggested)
        dialog.setResponseEnabled("rename", enabled: !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        entry.onChanged {
            dialog.setResponseEnabled(
                "rename",
                enabled: !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            )
        }
        dialog.onResponse { [weak self] response in
            guard let self, response == "rename" else { return }
            renameSelectedNote(to: entry.text)
        }
        dialog.present(window)
        MainContext.idle {
            _ = entry.grabFocus()
            entry.selectAll()
        }
    }

    func renameSelectedNote(to newTitle: String) {
        guard savePendingEdits(), let selected = state.selectedNote else { return }
        let renamed = selected.retitled(newTitle)
        do {
            let saved = try repository.save(note: renamed)
            state.upsert(saved)
            refreshDirectorySnapshot(afterWriting: saved)
            renderSelection()
            persistWorkspaceState()
            toastOverlay.showPlainToast("Note renamed".localized)
        } catch {
            presentError(
                heading: "Could not rename note".localized,
                body: error.localizedDescription,
            )
        }
    }
}

extension MainWindow: UnsavedChangesHolder {
    /// `true` keeps the window open.
    func handleCloseRequest() -> Bool {
        guard saveBeforeClosing(orDiscardThen: { [weak self] in self?.window.close() }) else { return true }
        persistWorkspaceState()
        stopExternalChangeMonitor()
        previewScrollSyncScheduler.cancel()
        return false
    }

    func saveBeforeClosing(orDiscardThen proceed: @escaping @MainActor () -> Void) -> Bool {
        if discardsUnsavedChanges || savePendingEdits() { return true }
        guard activeUnsavedChangesDialog == nil else { return false }
        activeUnsavedChangesDialog = UnsavedChangesDialog.present(
            over: window,
            error: lastSaveError,
            saveElsewhereLabel: "Export note…".localized,
            onSaveElsewhere: { [weak self] in self?.exportSelectedNote() },
            onDiscard: { [weak self] in
                self?.discardsUnsavedChanges = true
                proceed()
            },
            onClosed: { [weak self] in self?.activeUnsavedChangesDialog = nil },
        )
        return false
    }

    func presentForUnsavedChanges() {
        window.present()
    }
}
