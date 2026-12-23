import Adwaita
import Foundation

enum DroppedImageImportError: Error, LocalizedError, Equatable {
    case noSelectedNote
    case unsupportedFile(String)

    var errorDescription: String? {
        switch self {
        case .noSelectedNote:
            "Open or create a note before dropping or pasting images.".localized
        case let .unsupportedFile(filename):
            String(format: "Unsupported image type for %@.".localized, filename)
        }
    }
}

@MainActor
extension MainWindow {
    func presentNoteContextMenu(forNoteID noteID: UUID, x: Int, y: Int) {
        noteContextDeferredAction = nil
        noteContextMenuRequestID &+= 1
        let requestID = noteContextMenuRequestID
        dismissNoteContextMenu(cancelPendingPresentation: false)
        presentNoteContextMenuIfReady(forNoteID: noteID, x: x, y: y, requestID: requestID)
    }

    func presentNoteContextMenuIfReady(
        forNoteID noteID: UUID,
        x: Int,
        y: Int,
        requestID: UInt,
        remainingAttempts: Int = 20,
    ) {
        // Look up the row by its index in `sidebar.renderedItems`,
        // which matches the ListBox row order one-to-one. Looking
        // it up in `displayedNotes` (which filters out folders and
        // the trash entry) used to skew the index whenever the
        // sidebar had any folder rows above the clicked note —
        // `rowAt(skewedIndex)` then resolved to the row above the
        // one the user clicked, so the popover arrow planted into
        // the wrong row.
        guard requestID == noteContextMenuRequestID,
              let rowIndex = sidebar.renderedItems.firstIndex(where: { item in
                  if case let .note(noteItem) = item { return noteItem.note.id == noteID }
                  return false
              }),
              let row = sidebar.list.rowAt(rowIndex)
        else {
            return
        }
        guard row.root != nil, row.width > 0, row.height > 0 else {
            guard remainingAttempts > 0 else { return }
            MainContext.delay(for: .milliseconds(10)) { [weak self] in
                self?.presentNoteContextMenuIfReady(
                    forNoteID: noteID,
                    x: x,
                    y: y,
                    requestID: requestID,
                    remainingAttempts: remainingAttempts - 1,
                )
            }
            return
        }

        let popover = Popover()
        popover.hasArrow = true
        popover.position = .bottom
        popover.autohide = true
        popover.child = makeNoteContextPopoverContent()
        popover.onClosed { [weak self, weak popover] in
            guard let self, let popover else { return }
            if popover.root != nil {
                popover.unparent()
            }
            if noteContextMenu === popover {
                noteContextMenu = nil
            }
            noteContextHandlers = [:]
            noteContextMenuLabels = []
        }
        guard popover.present(from: row, x: x, y: y) else {
            guard remainingAttempts > 0 else { return }
            MainContext.delay(for: .milliseconds(10)) { [weak self] in
                self?.presentNoteContextMenuIfReady(
                    forNoteID: noteID,
                    x: x,
                    y: y,
                    requestID: requestID,
                    remainingAttempts: remainingAttempts - 1,
                )
            }
            return
        }
        noteContextMenu = popover
    }

    func dismissNoteContextMenu(cancelPendingPresentation: Bool = true) {
        if cancelPendingPresentation {
            noteContextMenuRequestID &+= 1
        }
        guard let noteContextMenu else { return }
        self.noteContextMenu = nil
        noteContextHandlers = [:]
        noteContextMenuLabels = []
        let deferredAction = noteContextDeferredAction
        noteContextDeferredAction = nil
        noteContextMenu.popdown()
        if noteContextMenu.root != nil {
            noteContextMenu.unparent()
        }
        if let deferredAction {
            MainContext.idle(deferredAction)
        }
    }

    func runAfterNoteContextMenuClosure(_ action: @escaping @MainActor () -> Void) {
        guard noteContextMenu != nil else {
            action()
            return
        }
        noteContextDeferredAction = action
        dismissNoteContextMenu()
    }

    func makeNoteContextPopoverContent() -> Widget {
        noteContextMenuLabels = [
            "Rename note…".localized,
            "Duplicate note".localized,
            "Move to…".localized,
            "Export note…".localized,
            "Copy note ID".localized,
            "Delete…".localized,
        ]

        let content = Box(orientation: .vertical, spacing: 2)
        content.setMargins(4)

        let renameAction: @MainActor () -> Void = { [weak self] in
            self?.presentRenameDialogForSelectedNote()
        }
        let duplicateAction: @MainActor () -> Void = { [weak self] in
            self?.duplicateSelectedNote()
        }
        let moveAction: @MainActor () -> Void = { [weak self] in
            self?.presentMoveNoteDialogForSelectedNote()
        }
        let exportAction: @MainActor () -> Void = { [weak self] in
            self?.exportSelectedNote()
        }
        let copyIDAction: @MainActor () -> Void = { [weak self] in
            self?.copySelectedNoteID()
        }
        let deleteAction: @MainActor () -> Void = { [weak self] in
            self?.presentDeleteConfirmationForSelectedNote()
        }

        let renameButton = makeNoteContextButton(label: "Rename note…".localized) { [weak self] in
            self?.runAfterNoteContextMenuClosure(renameAction)
        }
        let duplicateButton = makeNoteContextButton(label: "Duplicate note".localized) { [weak self] in
            self?.runAfterNoteContextMenuClosure(duplicateAction)
        }
        let moveButton = makeNoteContextButton(label: "Move to…".localized) { [weak self] in
            self?.runAfterNoteContextMenuClosure(moveAction)
        }
        let exportButton = makeNoteContextButton(label: "Export note…".localized) { [weak self] in
            self?.runAfterNoteContextMenuClosure(exportAction)
        }
        let copyIDButton = makeNoteContextButton(label: "Copy note ID".localized) { [weak self] in
            self?.runAfterNoteContextMenuClosure(copyIDAction)
        }
        let deleteButton = makeNoteContextButton(label: "Delete…".localized, destructive: true) { [weak self] in
            self?.runAfterNoteContextMenuClosure(deleteAction)
        }

        [renameButton, duplicateButton, moveButton, exportButton, copyIDButton, deleteButton].forEach(content.append)
        noteContextHandlers = [
            "Rename note…": renameAction,
            "Duplicate note": duplicateAction,
            "Move to…": moveAction,
            "Export note…": exportAction,
            "Copy note ID": copyIDAction,
            "Delete…": deleteAction,
        ]
        return content
    }

    func makeNoteContextButton(
        label: String,
        destructive: Bool = false,
        handler: @escaping @MainActor () -> Void,
    ) -> Button {
        let button = Button()
        button.addCSSClass(.flat)
        button.hasFrame = false
        button.hexpand = true
        button.halign = .fill

        let title = Label(label)
        title.xalign = 0
        title.hexpand = true

        let row = Box(orientation: .horizontal, spacing: 0)
        row.hexpand = true
        row.halign = .fill
        row.append(title)
        button.child = row

        if destructive {
            button.addCSSClass(.destructiveAction)
        }
        // See `MacOSClickWorkaround` for the rationale behind the
        // CAPTURE-phase GestureClick — every clickable widget in this
        // app routes through that helper on macOS.
        MacOSClickWorkaround.onClick(button, handler: handler)
        return button
    }

    func copySelectedNoteID() {
        guard let selected = state.selectedNote else { return }
        copyNoteID(selected)
    }

    func copyNoteID(_ note: Note) {
        lastCopiedNoteID = note.stableID
        window.clipboard.setText(note.stableID)
        toastOverlay.showPlainToast("Copied note ID".localized)
    }

    func installEditorImageDropTarget() {
        let dropTarget = DropTarget.forFiles()
        dropTarget.onDropFiles { [weak self] urls in
            guard let self, !urls.isEmpty else { return false }
            do {
                try importDroppedImages(from: urls)
                return true
            } catch {
                presentError(
                    heading: "Could not add image".localized,
                    body: error.localizedDescription,
                )
                return false
            }
        }
        editor.view.addController(dropTarget)
    }

    func installEditorClipboardImagePaste() {
        editor.view.onPasteClipboard { [weak self] in
            guard let self else { return }
            // Trash-preview is read-only; let GTK's `editable = false`
            // drop the default paste, and skip our own intercepts so
            // we don't route content through importPasted* / a custom
            // text-insert either.
            guard self.previewedTrashedNoteID == nil else { return }
            // The paste-clipboard signal fires before GTK does the
            // actual paste, so we have one synchronous chance to
            // intercept it. Probe the clipboard formats up front and
            // short-circuit only when we know we'll be handling the
            // paste ourselves — the async reads that follow land
            // several main-loop turns later, by which point the
            // default text-paste path would have already run.
            let clipboard = editor.view.clipboard
            if clipboard.containsImage {
                editor.view.stopSignalEmission(named: "paste-clipboard")
                clipboard.readTexture { [weak self] texture in
                    guard let self,
                          let texture,
                          let pngData = texture.encodedPNGData()
                    else { return }
                    do {
                        try importPastedImage(pngData: pngData)
                    } catch {
                        presentError(
                            heading: "Could not paste image".localized,
                            body: error.localizedDescription,
                        )
                    }
                }
            } else if clipboard.containsFiles {
                // Nautilus and other file managers put copied items on
                // the clipboard as a `GdkFileList`. Reuse the existing
                // drop-import path so behaviour stays identical
                // (uniqueness, sanitization, orphan-tracking) — the
                // only difference between drop and paste is the
                // trigger.
                editor.view.stopSignalEmission(named: "paste-clipboard")
                clipboard.readFiles { [weak self] urls in
                    guard let self, !urls.isEmpty else { return }
                    do {
                        try importDroppedImages(from: urls)
                    } catch {
                        presentError(
                            heading: "Could not paste files".localized,
                            body: error.localizedDescription,
                        )
                    }
                }
            } else {
                // Text paste: snapshot the cursor context now (the
                // async readText runs several main-loop turns later
                // and the user might have moved the cursor by then),
                // suppress GTK's default paste, and decide wrap vs.
                // plain insert from the helper.
                let selection = self.selectedTextInBuffer()
                let textBefore = self.textBeforeCursor()
                editor.view.stopSignalEmission(named: "paste-clipboard")
                clipboard.readText { [weak self] text in
                    guard let self, let text else { return }
                    self.handleClipboardTextPaste(
                        clipboardText: text,
                        selectedText: selection,
                        textBefore: textBefore,
                    )
                }
            }
        }
    }

    /// Substring of the editor buffer up to the start of the current
    /// selection (or the cursor when there is no selection). Used to
    /// give ``MarkdownLinkPaste/isInCodeContext(textBefore:)`` enough
    /// context to spot fenced/inline code spans. The selection counts
    /// Unicode scalars (GtkTextIter offsets), not Characters.
    func textBeforeCursor() -> String {
        let fullText = editor.buffer.text
        let cursor = fullText.index(atTextBufferOffset: editor.buffer.selectedRange.lowerBound)
        return String(fullText.unicodeScalars[..<cursor])
    }

    func selectedTextInBuffer() -> String {
        let range = editor.buffer.selectedRange
        guard !range.isEmpty else { return "" }
        let fullText = editor.buffer.text
        let lower = fullText.index(atTextBufferOffset: range.lowerBound)
        let upper = fullText.index(atTextBufferOffset: range.upperBound)
        return String(fullText.unicodeScalars[lower ..< upper])
    }

    func handleClipboardTextPaste(
        clipboardText: String,
        selectedText: String,
        textBefore: String,
    ) {
        let inCode = MarkdownLinkPaste.isInCodeContext(textBefore: textBefore)
        let action = MarkdownLinkPaste.transform(
            clipboardText: clipboardText,
            selectedText: selectedText,
            isInCodeContext: inCode,
            isLinkDestination: MarkdownLinkPaste.isLinkDestination(textBefore: textBefore, textAfter: textAfterSelection()),
        )
        let textToInsert: String
        switch action {
        case let .wrap(wrapped):
            textToInsert = wrapped
        case .passThrough:
            textToInsert = clipboardText
        }
        // Replicate GTK's default behaviour of replacing any active
        // selection on paste — we fully own this branch now.
        let selectionRange = editor.buffer.selectedRange
        editor.buffer.beginUserAction()
        if !selectionRange.isEmpty {
            editor.buffer.delete(range: selectionRange)
        }
        editor.buffer.insertAtCursor(textToInsert)
        editor.buffer.endUserAction()
    }

    private func textAfterSelection() -> String {
        let fullText = editor.buffer.text
        return String(fullText.unicodeScalars[fullText.index(atTextBufferOffset: editor.buffer.selectedRange.upperBound)...])
    }

    func importDroppedImages(from sourceURLs: [URL]) throws {
        // The drop target is attached to `editor.view` directly, so
        // GTK's `editable = false` doesn't block it — the trashed-note
        // preview would otherwise let a drop write image markdown
        // into the regular note that's still pinned in `state`.
        guard previewedTrashedNoteID == nil else {
            throw DroppedImageImportError.noSelectedNote
        }
        guard let selected = currentEditedNoteSnapshot() else {
            throw DroppedImageImportError.noSelectedNote
        }
        if let unsupported = sourceURLs.first(where: { !NotesRepository.supportsImageAssetImport(from: $0) }) {
            throw DroppedImageImportError.unsupportedFile(unsupported.lastPathComponent)
        }

        let snippets = try sourceURLs.map { sourceURL in
            let relativePath = try repository.importImageAsset(from: sourceURL, for: selected)
            return "![\(Self.droppedImageAltText(for: sourceURL))](\(relativePath))"
        }

        refreshDirectorySnapshot(afterWriting: selected)
        editor.buffer.insertAtCursor(snippets.joined(separator: "\n"))
        toastOverlay.showPlainToast(nlocalized("Image added to note", "Images added to note", count: UInt(sourceURLs.count)))
    }

    /// Saves clipboard image bytes into the active note's `assets/`
    /// folder under a `pasted.png` / `pasted-2.png` filename and inserts
    /// a `![](path)` reference at the cursor. Used by the Ctrl+V paste
    /// handler — the GUI layer is responsible for decoding the
    /// `GdkClipboard` texture into PNG bytes before calling this.
    func importPastedImage(pngData: Data) throws {
        // Same reasoning as `importDroppedImages` — the paste-clipboard
        // intercept fires before GTK's editable check, so we have to
        // refuse pastes ourselves while previewing a trashed note.
        guard previewedTrashedNoteID == nil else {
            throw DroppedImageImportError.noSelectedNote
        }
        guard let selected = currentEditedNoteSnapshot() else {
            throw DroppedImageImportError.noSelectedNote
        }
        let relativePath = try repository.importImageAsset(
            data: pngData,
            baseName: "pasted",
            fileExtension: "png",
            for: selected,
        )
        refreshDirectorySnapshot(afterWriting: selected)
        editor.buffer.insertAtCursor("![](\(relativePath))")
        toastOverlay.showPlainToast("Image pasted into note".localized)
    }

    func importNote() {
        let dialog = FileDialog()
        dialog.title = "Import into Library".localized
        dialog.modal = true
        dialog.acceptLabel = "Import".localized
        dialog.setFilters([
            FileFilter(name: "Markdown".localized, suffixes: ["md", "markdown", "txt"]),
            FileFilter(name: "All files".localized, patterns: ["*"]),
        ])
        activeFileDialog = dialog
        dialog.open(parent: window.root ?? window) { [weak self] result in
            guard let self else { return }
            activeFileDialog = nil
            let path: String?
            switch result {
            case let .success(value):
                path = value
            case let .failure(error):
                presentError(
                    heading: "Could not open import dialog".localized,
                    body: error.message,
                )
                return
            }
            guard let path, savePendingEdits() else { return }
            do {
                clearSearchIfNeeded()
                let note = try repository.importNote(from: URL(fileURLWithPath: path))
                clearTrashedNotePreviewMode()
                state.upsert(note)
                refreshDirectorySnapshot(afterWriting: note)
                renderSelection()
                persistWorkspaceState()
                toastOverlay.showPlainToast(String(format: "Imported %@".localized, MathInlineText.readable(note.title)))
            } catch {
                presentError(
                    heading: "Could not import note".localized,
                    body: error.localizedDescription,
                )
            }
        }
    }

    func openMarkdownFile() {
        let dialog = FileDialog()
        dialog.title = "Open Markdown File".localized
        dialog.modal = true
        dialog.acceptLabel = "Open".localized
        dialog.setFilters([
            FileFilter(name: "Markdown".localized, suffixes: ["md", "markdown", "txt"]),
            FileFilter(name: "All files".localized, patterns: ["*"]),
        ])
        activeFileDialog = dialog
        dialog.open(parent: window.root ?? window) { [weak self] result in
            guard let self else { return }
            activeFileDialog = nil
            let path: String?
            switch result {
            case let .success(value):
                path = value
            case let .failure(error):
                presentError(
                    heading: "Could not open file dialog".localized,
                    body: error.message,
                )
                return
            }
            guard let path else { return }
            do {
                try openExternalDocumentHandler(URL(fileURLWithPath: path))
            } catch {
                presentError(
                    heading: "Could not open markdown file".localized,
                    body: error.localizedDescription,
                )
            }
        }
    }

    func exportSelectedNote() {
        guard let selected = state.selectedNote else { return }
        let dialog = FileDialog()
        dialog.title = "Export Note".localized
        dialog.modal = true
        dialog.acceptLabel = "Export".localized
        dialog.initialName = selected.suggestedExportFilename
        dialog.setFilters([
            FileFilter(name: "Markdown".localized, suffixes: ["md", "markdown", "txt"]),
            FileFilter(name: "All files".localized, patterns: ["*"]),
        ])
        activeFileDialog = dialog
        dialog.save(parent: window.root ?? window) { [weak self] result in
            guard let self else { return }
            activeFileDialog = nil
            let path: String?
            switch result {
            case let .success(value):
                path = value
            case let .failure(error):
                presentError(
                    heading: "Could not open export dialog".localized,
                    body: error.message,
                )
                return
            }
            guard let path else { return }
            performExport(
                of: selected,
                to: URL(fileURLWithPath: path),
                assetsCollision: .fail,
            )
        }
    }

    private func performExport(
        of note: Note,
        to destinationURL: URL,
        assetsCollision: NoteExportAssetCollision,
    ) {
        do {
            let outcome = try repository.export(
                note: note,
                to: destinationURL,
                assetsCollision: assetsCollision,
            )
            toastOverlay.showPlainToast(exportSuccessMessage(for: note, outcome: outcome))
        } catch let error as NoteExportError {
            switch error {
            case .assetsDestinationExists:
                presentAssetsCollisionConfirmation(for: note, destination: destinationURL)
            }
        } catch {
            presentError(
                heading: "Could not export note".localized,
                body: error.localizedDescription,
            )
        }
    }

    private func exportSuccessMessage(for note: Note, outcome: NoteExportOutcome) -> String {
        guard outcome.assetsCopied > 0 else {
            return String(format: "Exported %@".localized, MathInlineText.readable(note.title))
        }
        let suffix = nlocalized("asset", "assets", count: UInt(outcome.assetsCopied))
        return String(format: "Exported %@ with %d %@".localized, MathInlineText.readable(note.title), outcome.assetsCopied, suffix)
    }

    private func presentAssetsCollisionConfirmation(for note: Note, destination: URL) {
        let dialog = AlertDialog(
            heading: "Replace existing assets?".localized,
            body: "An \"assets\" folder already exists alongside the export. Merging will overwrite files with the same name.".localized,
        )
        dialog.addResponse("cancel", label: "Cancel".localized)
        dialog.addResponse("merge", label: "Merge".localized)
        dialog.defaultResponse = "merge"
        dialog.closeResponse = "cancel"
        dialog.setResponseAppearance("merge", appearance: .destructive)
        dialog.onResponse { [weak self] response in
            guard let self, response == "merge" else { return }
            performExport(of: note, to: destination, assetsCollision: .merge)
        }
        dialog.present(window)
    }

    func openNotesFolder() {
        do {
            let folderURL = try ensureNotesDirectoryExists()
            try directoryOpener(folderURL)
        } catch {
            presentError(
                heading: "Could not open notes folder".localized,
                body: NotesDirectoryErrorMessage.userFriendly(for: error),
            )
        }
    }

    func ensureNotesDirectoryExists() throws -> URL {
        let folderURL = repository.notesDirectoryURL.standardizedFileURL
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        return folderURL
    }

    func presentAboutDialog() {
        let about = AboutDialog(
            appName: "Swifty Notes",
            version: BuildInfo.version,
            developer: "Sergey Armodin",
            appIcon: AppIdentity.identifier,
            website: "https://github.com/makoni/swifty-notes-gtk",
            issueUrl: "https://github.com/makoni/swifty-notes-gtk/issues",
            copyright: "© 2026 Sergey Armodin",
            licenseType: .mit,
        )
        about.comments = "A native GTK markdown notes app written in Swift using swift-adwaita.".localized
        about.supportUrl = "https://github.com/makoni/swifty-notes-gtk"
        about.addLink("Source Code".localized, url: "https://github.com/makoni/swifty-notes-gtk")
        // The math engine and what it embeds (KaTeX's metrics and fonts,
        // mhchem's chemistry tables); full texts ship in the package's
        // licenses/ratex directory.
        about.addLegalSection("RaTeX", copyright: "© erweixin", licenseType: GTK_LICENSE_MIT_X11, license: nil)
        about.addLegalSection(
            "KaTeX",
            copyright: "© 2013–2020 Khan Academy and other contributors",
            licenseType: GTK_LICENSE_MIT_X11,
            license: nil
        )
        about.addLegalSection(
            "KaTeX fonts".localized,
            copyright: "© 2009–2010 Design Science, Inc.\n© 2014–2018 Khan Academy",
            licenseType: GTK_LICENSE_CUSTOM,
            license: "SIL Open Font License, Version 1.1 — <a href=\"https://openfontlicense.org\">openfontlicense.org</a>"
        )
        about.addLegalSection(
            "mhchem",
            copyright: "© 2011–2015 The MathJax Consortium\n© 2015–2018 Martin Hensel",
            licenseType: GTK_LICENSE_APACHE_2_0,
            license: nil
        )
        about.onClosed { [weak self, weak about] in
            guard let self, let about, activeAboutDialog === about else { return }
            activeAboutDialog = nil
        }
        activeAboutDialog = about
        about.present(menuButton.root ?? window)
    }

    func presentSettingsWindow() {
        if let activeSettingsWindow {
            activeSettingsWindow.present()
            return
        }
        guard let application = Application.current else {
            presentError(
                heading: "Could not open settings".localized,
                body: "The application instance is not available.".localized,
            )
            return
        }

        let settingsWindow = SettingsWindow(
            application: application,
            parentWindow: window,
            currentSettings: appSettings,
            currentNotesDirectory: repository.notesDirectoryURL,
            defaultNotesDirectory: NotesRepository.fallbackNotesDirectory(),
            applyNotesDirectoryChange: { [weak self] directory in
                guard let self else {
                    throw CocoaError(.userCancelled)
                }
                return try changeNotesDirectory(to: directory)
            },
            applySettingsChange: { [weak self] settings in
                guard let self else {
                    throw CocoaError(.userCancelled)
                }
                return try updateAppSettings(settings)
            },
            openDirectory: { [weak self] url in
                guard let self else {
                    throw CocoaError(.userCancelled)
                }
                try openDirectoryFromSettings(url)
            },
        )
        settingsWindow.window.onDestroy { [weak self, weak settingsWindow] in
            guard let self, let settingsWindow, activeSettingsWindow === settingsWindow else { return }
            activeSettingsWindow = nil
        }
        activeSettingsWindow = settingsWindow
        settingsWindow.present()
    }

    func openDirectoryFromSettings(_ folderURL: URL) throws {
        try MainWindow.openDirectoryInSystemFileManager(folderURL)
    }

    func changeNotesDirectory(
        to directory: URL,
        targetSettings explicitTargetSettings: AppSettings? = nil,
    ) throws -> URL {
        let defaultDirectory = NotesRepository.fallbackNotesDirectory()
        let targetSettings = (
            explicitTargetSettings
                ?? appSettings.updatingNotesDirectory(
                    directory.standardizedFileURL,
                    defaultDirectory: defaultDirectory,
                ),
        ).normalized(defaultDirectory: defaultDirectory)
        let targetDirectory = targetSettings.resolvedNotesDirectory(defaultDirectory: defaultDirectory)
        let currentDirectory = repository.notesDirectoryURL.standardizedFileURL
        guard targetDirectory != currentDirectory else {
            if targetSettings != appSettings {
                // The folder in use only stood in for one that is unavailable;
                // now it is the user's choice.
                try appSettingsStore.save(targetSettings)
                applyRuntimeSettings(targetSettings, shouldRefreshPreview: false)
            }
            return currentDirectory
        }
        // The configured folder is back, and holds notes of its own. Return to
        // it; the notes made meanwhile stay where they are.
        let returnsToConfiguredDirectory = targetDirectory == appSettings.customNotesDirectoryURL
            && (try? FileManager.default.contentsOfDirectory(atPath: targetDirectory.path(percentEncoded: false)))?.isEmpty == false

        try saveModifiedNoteBeforeStorageMove()
        stopExternalChangeMonitor()
        do {
            try repository.ensureNotesDirectory()
            if !returnsToConfiguredDirectory {
                try NotesDirectoryRelocator.relocate(from: currentDirectory, to: targetDirectory)
            }
            do {
                try appSettingsStore.save(targetSettings)
            } catch {
                guard !returnsToConfiguredDirectory else { throw error }
                do {
                    try NotesDirectoryRelocator.relocate(from: targetDirectory, to: currentDirectory)
                } catch let rollbackError {
                    throw MainWindow.DirectoryOpenFailure(
                        message: [
                            error.localizedDescription,
                            "Rollback failed: \(rollbackError.localizedDescription)",
                        ].joined(separator: "\n"),
                    )
                }
                throw error
            }

            repository = NotesRepository(notesDirectory: targetDirectory, prunesUnusedAssets: returnsToConfiguredDirectory)
            let notes = try repository.loadNotes()
            state.setNotes(notes)
            if returnsToConfiguredDirectory {
                clearTrashedNotePreviewMode()
                state.setTrashedNotes(try repository.trashedNotes())
            }
            reportUnreadableNotes()
            refreshFolderList()
            directorySnapshot = try repository.directoryMonitorSnapshot()
            deferredExternalSnapshot = nil
            externalReloadDeferred = false
            applyRuntimeSettings(targetSettings, shouldRefreshPreview: false)
            renderSelection()
            persistWorkspaceState()
            startExternalChangeMonitor()
            toastOverlay.showPlainToast("Notes folder updated".localized)
            return targetDirectory
        } catch {
            startExternalChangeMonitor()
            throw error
        }
    }

    func saveModifiedNoteBeforeStorageMove() throws {
        guard editor.buffer.modified, let noteToSave = currentEditedNoteSnapshot() else { return }
        state.upsert(noteToSave)
        let savedNote = try repository.save(note: noteToSave)
        handleSaveSuccess(savedNote, announceSuccess: false)
    }

    func reloadFromDisk(announce: Bool, forceDiscardingUnsavedChanges: Bool = false) {
        if editor.buffer.modified, !forceDiscardingUnsavedChanges {
            if !externalReloadDeferred {
                externalReloadDeferred = true
                toastOverlay.showPlainToast(
                    "Notes changed on disk. Save or reload to sync.".localized,
                    button: "Reload".localized,
                ) { [weak self] in
                    self?.reloadFromDisk(announce: true, forceDiscardingUnsavedChanges: true)
                }
            }
            return
        }

        do {
            let notes = try repository.loadNotes()
            state.setNotes(notes)
            state.setTrashedNotes((try? repository.trashedNotes()) ?? state.trashedNotes)
            reportUnreadableNotes()
            refreshFolderList()
            directorySnapshot = try repository.directoryMonitorSnapshot()
            deferredExternalSnapshot = nil
            externalReloadDeferred = false
            renderSelection()
            persistWorkspaceState()
            if announce {
                toastOverlay.showPlainToast("Notes reloaded from disk".localized)
            }
        } catch {
            // Do not try again, with another dialog, until something changes.
            directorySnapshot = (try? repository.directoryMonitorSnapshot()) ?? directorySnapshot
            presentError(
                heading: "Could not reload notes".localized,
                body: error.localizedDescription,
            )
        }
    }

    /// Names the notes the last load left out, each of them once.
    func reportUnreadableNotes() {
        let unreadable = repository.unreadableNotes
        let new = unreadable.filter { !reportedUnreadableNotes.contains($0) }
        reportedUnreadableNotes = Set(unreadable)
        guard !new.isEmpty else { return }
        var lines = new.prefix(10).map { "\($0.path): \($0.reason)" }
        if new.count > lines.count {
            lines.append("…")
        }
        presentError(
            heading: "Some notes could not be read".localized,
            body: "They are still in the notes folder:".localized + "\n\n" + lines.joined(separator: "\n"),
        )
    }

    func startExternalChangeMonitor() {
        stopExternalChangeMonitor()
        externalChangeMonitorID = MainContext.timeout(every: .milliseconds(1500)) { [weak self] in
            guard let self else { return false }
            pollForExternalChanges()
            return true
        }
    }

    func stopExternalChangeMonitor() {
        if let externalChangeMonitorID {
            MainContext.cancel(sourceId: externalChangeMonitorID)
            self.externalChangeMonitorID = nil
        }
        previewRefreshScheduler.cancel()
    }

    func pollForExternalChanges() {
        do {
            let latestSnapshot = try repository.directoryMonitorSnapshot()
            reportedExternalCheckFailure = false
            guard latestSnapshot != directorySnapshot else {
                applyDeferredExternalReloadIfPossible()
                return
            }

            if editor.buffer.modified {
                deferredExternalSnapshot = latestSnapshot
                if !externalReloadDeferred {
                    externalReloadDeferred = true
                    toastOverlay.showPlainToast(
                        "Notes changed on disk. Save or reload to sync.".localized,
                        button: "Reload".localized,
                    ) { [weak self] in
                        self?.reloadFromDisk(announce: true, forceDiscardingUnsavedChanges: true)
                    }
                }
                return
            }

            reloadFromDisk(announce: true, forceDiscardingUnsavedChanges: true)
        } catch {
            // The next poll is a moment away; say it once until one succeeds.
            guard !reportedExternalCheckFailure else { return }
            reportedExternalCheckFailure = true
            toastOverlay.showPlainToast("Could not inspect notes directory".localized)
        }
    }

    func applyDeferredExternalReloadIfPossible() {
        guard deferredExternalSnapshot != nil, !editor.buffer.modified else { return }
        reloadFromDisk(announce: true, forceDiscardingUnsavedChanges: true)
    }

    /// Accepts the disk as it is now. Only for callers that have just loaded
    /// every note again; after writing one, use
    /// ``refreshDirectorySnapshot(afterWriting:)``.
    func refreshDirectorySnapshot() {
        do {
            directorySnapshot = try repository.directoryMonitorSnapshot()
            deferredExternalSnapshot = nil
            externalReloadDeferred = false
        } catch {
            toastOverlay.showPlainToast("Could not update notes index".localized)
        }
    }

    /// Accepts our own change to `note` and nothing else. A change someone
    /// else made to another note stays a difference, so it is still reloaded:
    /// right after a save, or by the next poll.
    func refreshDirectorySnapshot(afterWriting note: Note) {
        do {
            let latest = try repository.directoryMonitorSnapshot()
            directorySnapshot = directorySnapshot.accepting(
                latest,
                forNoteDirectory: repository.noteDirectoryURL(for: note).lastPathComponent,
            )
            let hasForeignChanges = directorySnapshot != latest
            deferredExternalSnapshot = hasForeignChanges ? latest : nil
            externalReloadDeferred = externalReloadDeferred && hasForeignChanges
        } catch {
            toastOverlay.showPlainToast("Could not update notes index".localized)
        }
    }

    func persistWorkspaceState() {
        let width = max(window.width, window.defaultWidth)
        let height = max(window.height, window.defaultHeight)
        do {
            try stateStore.save(state.persistedState(windowWidth: width, windowHeight: height))
        } catch {
            toastOverlay.showPlainToast("Could not store workspace state".localized)
        }
    }

    func presentError(heading: String, body: String) {
        let dialog = AlertDialog(heading: heading, body: body)
        dialog.addResponse("ok", label: "OK".localized)
        dialog.defaultResponse = "ok"
        dialog.closeResponse = "ok"
        #if DEBUG
        debugLastError = (heading, body)
        #endif
        dialog.present(window)
    }

    private static func droppedImageAltText(for sourceURL: URL) -> String {
        let raw = sourceURL.deletingPathExtension().lastPathComponent
        let normalized = raw
            .replacingOccurrences(of: #"[_-]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? "Image" : normalized
    }
}
