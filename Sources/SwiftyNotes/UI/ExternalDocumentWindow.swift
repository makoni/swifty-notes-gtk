import Adwaita
import Foundation

// `internal` (not `private`) so the test suite can exercise
// `ExternalMarkdownDocumentStore.load` directly — regression tests
// for the "spaces in path" class of bug (issues #2, #3, #24) need
// to call into the store with a temp file whose name contains a
// space, and that's not reachable via the public `MainWindow` or
// `ExternalDocumentWindow` surface without standing up an entire
// GTK application context.
struct ExternalDocumentFileSnapshot: Equatable {
    let modifiedAt: TimeInterval
    let fileSize: UInt64
}

struct ExternalMarkdownDocument {
    let url: URL
    let content: String
    let snapshot: ExternalDocumentFileSnapshot
}

enum ExternalMarkdownDocumentStore {
    static func load(from fileURL: URL, fileManager: FileManager = .default) throws -> ExternalMarkdownDocument {
        let standardizedURL = fileURL.standardizedFileURL
        let content = try String(contentsOf: standardizedURL, encoding: .utf8)
        let snapshot = try snapshot(of: standardizedURL, fileManager: fileManager)
        return .init(url: standardizedURL, content: content, snapshot: snapshot)
    }

    static func save(content: String, to fileURL: URL, fileManager: FileManager = .default) throws -> ExternalMarkdownDocument {
        let standardizedURL = fileURL.standardizedFileURL
        // An atomic write replaces what is at the path. Through a symlink that
        // has to be the file it points to, not the link.
        let targetURL = try resolvingSymlinks(at: standardizedURL, fileManager: fileManager)
        let targetPath = targetURL.path(percentEncoded: false)
        // Replacing needs only a writable folder, so ask about the file itself.
        if fileManager.fileExists(atPath: targetPath), !fileManager.isWritableFile(atPath: targetPath) {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: targetPath])
        }
        let directoryURL = targetURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        guard let data = content.data(using: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        let permissions = try? fileManager.attributesOfItem(atPath: targetPath)[.posixPermissions]
        try data.write(to: targetURL, options: .atomic)
        if let permissions {
            try? fileManager.setAttributes([.posixPermissions: permissions], ofItemAtPath: targetPath)
        }
        return try load(from: standardizedURL, fileManager: fileManager)
    }

    /// The file at the end of a chain of symlinks, whether it exists or not.
    private static func resolvingSymlinks(at url: URL, fileManager: FileManager) throws -> URL {
        var current = url
        for _ in 0 ..< 40 {
            guard let destination = try? fileManager.destinationOfSymbolicLink(atPath: current.path(percentEncoded: false)) else {
                return current
            }
            current = destination.hasPrefix("/")
                ? URL(fileURLWithPath: destination)
                // Not standardized: `..` after a linked folder leaves the folder linked to.
                : current.deletingLastPathComponent().appendingPathComponent(destination, isDirectory: false)
        }
        throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path(percentEncoded: false)])
    }

    static func snapshot(of fileURL: URL, fileManager: FileManager = .default) throws -> ExternalDocumentFileSnapshot {
        let standardizedURL = fileURL.standardizedFileURL
        // `URL.path()` on Swift 6 returns a percent-encoded path
        // (`/Users/me/My%20Notes/foo.md`), but FileManager expects
        // a decoded native path. Without `percentEncoded: false`
        // every file whose name or any ancestor folder contains a
        // space silently fails to open — the same class of bug as
        // issues #2 and #3 that 1cb8e41 fixed in storage / CLI /
        // settings code. Regression covered by issue #24.
        // The attributes of a symlink do not change when its file does.
        let resolvedURL = try resolvingSymlinks(at: standardizedURL, fileManager: fileManager)
        let attributes = try fileManager.attributesOfItem(atPath: resolvedURL.path(percentEncoded: false))
        return .init(
            modifiedAt: (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
            fileSize: (attributes[.size] as? NSNumber)?.uint64Value ?? 0,
        )
    }
}

private extension AppearanceMode {
    var externalDocumentColorScheme: AdwColorScheme {
        switch self {
        case .system:
            .default
        case .light:
            .forceLight
        case .dark:
            .forceDark
        }
    }
}

@MainActor
final class ExternalDocumentWindow {
    let window: ApplicationWindow

    let renderer: MarkdownRenderer
    let autosave: AutosaveCoordinator
    private let autosaveDelayOverride: Duration?
    private(set) var autosaveDelay: Duration
    private let directoryOpener: (URL) throws -> Void
    private let importIntoLibrary: (URL) throws -> Note

    let preview = MarkdownPreview()
    var editor = MarkdownEditor()
    let headerTitle = WindowTitle(title: "", subtitle: "")
    let editorModeToggle = ToggleButton(label: "Editor".localized)
    let splitModeToggle = ToggleButton(label: "Split".localized)
    let previewModeToggle = ToggleButton(label: localizedWithContext("view mode", "Preview"))
    let viewModeSwitcher = Box(orientation: .horizontal, spacing: 0)
    let contentHost = Box(orientation: .vertical, spacing: 0)
    let editorContent = Box(orientation: .vertical, spacing: 0)
    let editorFormattingToolbar = EditorFormattingToolbar()
    let saveButton = Button(icon: .custom("document-save-symbolic"))
    let menuButton = MenuButton(icon: .custom("open-menu-symbolic"))
    let toastOverlay = ToastOverlay()
    let editorPreviewPane = Paned(orientation: .horizontal)
    let editorScroll = ScrolledWindow()

    /// Whether this window is the focused toplevel — the launcher's
    /// app-level actions (F9 / Ctrl+F / …) route here when true.
    var isWindowActive: Bool {
        window.isActive
    }

    /// Why the last save failed; shown when closing cannot save either.
    var lastSaveError: (any Error)?
    /// See ``MainWindow/discardsUnsavedChanges``.
    var discardsUnsavedChanges = false
    var activeUnsavedChangesDialog: AlertDialog?

    // Outline panel
    let outlineSidebar = OutlineSidebar()
    let outlineToggleButton = MainWindow.iconButton(named: "view-list-bullet-symbolic")
    let quickJumpButton = MainWindow.iconButton(named: "system-search-symbolic")
    let outlineSplitView = OverlaySplitView()
    var currentHeadings: [Heading] = []
    var isOutlineVisible = false
    var outlineScrollSpyDriver: OutlineScrollSpyDriver?
    var outlineRecentJumps = RecentJumps()
    var activeCommandPalette: CommandPaletteWindow?

    // Find / Replace
    let findReplaceBar = FindReplaceBar()
    let previewFindReplaceBar = FindReplaceBar()
    let previewPaneContent = Box(orientation: .vertical, spacing: 0)
    /// Shared find/replace plumbing — the same coordinator
    /// ``MainWindow`` uses, so the two windows can never drift.
    lazy var findReplace = FindReplaceCoordinator(
        editorBar: findReplaceBar,
        previewBar: previewFindReplaceBar,
        editor: editor,
        preview: preview,
        keyCaptureWindow: window,
        viewMode: { [weak self] in self?.viewMode ?? .split },
        presentToast: { [weak self] message in
            self?.toastOverlay.addToast(Toast.plain(message))
        },
    )

    lazy var saveAsAction = SimpleAction(name: "save-document-as") { [weak self] in
        self?.saveDocumentAs()
    }

    lazy var importIntoLibraryAction = SimpleAction(name: "import-document-into-library") { [weak self] in
        self?.importCurrentDocumentIntoLibrary()
    }

    lazy var revealInFolderAction = SimpleAction(name: "reveal-document-folder") { [weak self] in
        self?.revealDocumentInFolder()
    }

    lazy var reloadAction = SimpleAction(name: "reload-document") { [weak self] in
        self?.reloadFromDisk(announce: true)
    }

    private(set) var fileURL: URL
    private var fileSnapshot: ExternalDocumentFileSnapshot
    private var deferredExternalSnapshot: ExternalDocumentFileSnapshot?
    private var externalChangeMonitorID: SourceID?
    private var externalReloadDeferred = false
    /// The last look at the file failed, and the user knows.
    private var reportedExternalCheckFailure = false
    private var activeFileDialog: FileDialog?
    private lazy var previewRefreshScheduler = PreviewRefreshScheduler(
        render: { [weak self] blocks, baseDirectory in
            self?.renderPreviewNow(blocks: blocks, baseDirectory: baseDirectory)
        },
        fallbackBaseDirectory: { [weak self] in
            self?.fileURL.deletingLastPathComponent() ?? FileManager.default.temporaryDirectory
        },
        shouldDeferRender: { [weak self] in
            self?.shouldDeferPreviewRender() ?? false
        },
        onRendered: { [weak self] in
            self?.syncPreviewScroll()
        },
    )
    private lazy var previewScrollSyncScheduler = PreviewScrollSyncScheduler(
        sync: { [weak self] in
            self?.syncPreviewScroll()
        },
    )
    private lazy var previewPaneDivider = PreviewPaneDivider(
        pane: editorPreviewPane,
        previewContent: previewPaneContent,
        host: .init(
            estimatedRoomWidth: { [weak self] in self?.estimatedPreviewContainerWidth ?? 0 },
            isSplit: { [weak self] in self?.viewMode == .split },
            preferredPreviewWidth: { [weak self] in self?.preferredPreviewWidth ?? WorkspaceState.defaultPreviewWidth },
            setPreferredPreviewWidth: { [weak self] in self?.preferredPreviewWidth = $0 },
            editorWidthChanged: { [weak self] in self?.updateEditorFormattingToolbarLayout(forWidth: $0) },
        ),
    )
    private var suppressEditorChange = false
    private var suppressViewModeToggleChange = false
    private var hasPresented = false
    // Internal getter for the find/replace routing; setting must go
    // through the view-mode transition (see `applyViewMode`) so the
    // pane reparenting, toggle state, and scroll-spy rebind stay in
    // sync — hence private(set). The initial value comes from
    // ``AppSettings/externalDocumentViewMode`` (assigned in `init` before
    // `buildUI` runs its first `applyViewMode`); changing the preference
    // later never switches windows that are already open.
    private(set) var viewMode: EditorViewMode
    private var preferredPreviewWidth = WorkspaceState.defaultPreviewWidth
    private var editorFormattingButtons: [MarkdownFormattingAction: Button] {
        editorFormattingToolbar.buttons
    }
    private var isEditorFormattingToolbarCompact: Bool {
        editorFormattingToolbar.isCompact
    }
    private var isEditorFormattingToolbarUsingTwoRows: Bool {
        editorFormattingToolbar.isUsingTwoRows
    }
    private var tableSizePicker: TableSizePicker?
    private(set) var overflowMenuSectionTitles: [String] = []
    private(set) var overflowMenuItemsBySection: [String: [String]] = [:]
#if DEBUG
    private var previewBlockBuildCount = 0
#endif
    private var previewBlockBuilder = IncrementalPreviewBlockBuilder()
    /// Mirrors `AppSettings.renderEmojiShortcodes`; refreshed in
    /// `applyRuntimeSettings` and fed to the preview block builder.
    private var renderEmojiShortcodes = true

    init(
        application: Application,
        fileURL: URL,
        renderer: MarkdownRenderer,
        autosave: AutosaveCoordinator,
        appSettings: AppSettings = .default,
        autosaveDelay: Duration? = nil,
        directoryOpener: @escaping (URL) throws -> Void = MainWindow.openDirectoryInSystemFileManager,
        importIntoLibrary: @escaping (URL) throws -> Note = { fileURL in
            try NotesRepository(notesDirectory: NotesRepository.fallbackNotesDirectory(), prunesUnusedAssets: false).importNote(from: fileURL)
        },
    ) throws {
        let loadedDocument = try ExternalMarkdownDocumentStore.load(from: fileURL)
        self.renderer = renderer
        self.autosave = autosave
        autosaveDelayOverride = autosaveDelay
        self.autosaveDelay = autosaveDelay ?? .seconds(appSettings.autosaveDelaySeconds)
        self.directoryOpener = directoryOpener
        self.importIntoLibrary = importIntoLibrary
        self.fileURL = loadedDocument.url
        fileSnapshot = loadedDocument.snapshot
        // Start in the preferred mode before `buildUI` runs its first
        // `applyViewMode` so toggles and panes match from the first frame.
        viewMode = appSettings.externalDocumentViewMode

        window = ApplicationWindow(application: application)
        window.iconName = AppIdentity.identifier
        let preferredSize = MainWindow.clampedWindowSize(width: 1100, height: 760)
        window.setDefaultSize(width: preferredSize.width, height: preferredSize.height)

        buildUI()
        applyRuntimeSettings(appSettings, shouldRefreshPreview: false)
        preview.attach(to: window)
        preview.taskCheckboxToggleHandler = { [weak self] taskIndex in
            self?.handleTaskCheckboxToggle(at: taskIndex)
        }
        configureActionsAndMenu()
        wireSignals()
        loadDocument(loadedDocument)
    }

    func present() {
        window.present()
        guard !hasPresented else { return }
        hasPresented = true
        startExternalChangeMonitor()
        MainContext.idle { [weak self] in
            self?.refreshPreview()
            self?.applyViewMode(animated: false)
            self?.focusPrimaryContentIfNeeded()
        }
    }
}

@MainActor
private extension ExternalDocumentWindow {
    func buildUI() {
        saveButton.addCSSClass(.flat)
        menuButton.addCSSClass(.flat)
        menuButton.hasFrame = false
        configureViewModeToggleContent()
        #if os(macOS)
        // Same live-theme-refresh hook as MainWindow — see
        // BundledIconRefreshRegistry for rationale.
        BundledIconRefreshRegistry.shared.register { [weak self] in
            guard let self else { return false }
            self.configureViewModeToggleContent()
            return true
        }
        #endif
        splitModeToggle.setGroup(editorModeToggle)
        previewModeToggle.setGroup(editorModeToggle)
        viewModeSwitcher.addCSSClass("linked")
        viewModeSwitcher.append(editorModeToggle)
        viewModeSwitcher.append(splitModeToggle)
        viewModeSwitcher.append(previewModeToggle)
        editorFormattingToolbar.onAction = { [weak self] action in
            self?.applyEditorFormatting(action)
        }
        configureToolbarAccessibility()
        configureToolbarTooltips()

        let header = HeaderBar()
        header.titleWidget = headerTitle
        header.packStart(saveButton)
        header.packEnd(menuButton)
        header.packEnd(outlineToggleButton)
        header.packEnd(quickJumpButton)
        header.packEnd(viewModeSwitcher)

        outlineToggleButton.addCSSClass(.flat)
        quickJumpButton.addCSSClass(.flat)
        configureOutlineToolbarButtons()

        editorScroll.child = editor.view
        editorScroll.setPolicy(horizontal: .automatic, vertical: .automatic)
        editorScroll.hexpand = true
        editorScroll.vexpand = true
        editorScroll.overlayScrolling = false
        #if os(macOS)
        editorScroll.kineticScrolling = false
        #endif
        editorContent.hexpand = true
        editorContent.vexpand = true
        contentHost.hexpand = true
        contentHost.vexpand = true

        editorContent.append(editorFormattingToolbar.scrolled)
        editorContent.append(Separator())
        editorContent.append(findReplaceBar.root)
        editorContent.append(editorScroll)

        previewFindReplaceBar.isReadOnly = true
        previewPaneContent.hexpand = true
        previewPaneContent.vexpand = true
        previewPaneContent.append(previewFindReplaceBar.root)
        previewPaneContent.append(preview.rootScroll)

        editorPreviewPane.startChild = editorContent
        editorPreviewPane.resizeStartChild = true
        editorPreviewPane.resizeEndChild = false
        editorPreviewPane.shrinkStartChild = false
        editorPreviewPane.shrinkEndChild = true
        editorPreviewPane.wideHandle = true
        contentHost.append(editorPreviewPane)

        let toolbar = ToolbarView()
        toolbar.addTopBar(header)

        outlineSplitView.pinSidebar = true
        outlineSplitView.sidebarPosition = .end
        outlineSplitView.enableShowGesture = false
        outlineSplitView.enableHideGesture = false
        outlineSplitView.minSidebarWidth = Double(PaneLayout.minimumOutlineWidth)
        outlineSplitView.maxSidebarWidth = Double(PaneLayout.maximumOutlineWidth)
        outlineSplitView.sidebarWidthFraction = PaneLayout.outlineWidthFraction
        outlineSplitView.sidebar = outlineSidebar.root
        outlineSplitView.content = contentHost
        outlineSplitView.showSidebar = false

        toolbar.content = outlineSplitView

        toastOverlay.child = toolbar
        window.setContent(toastOverlay)
        applyViewMode(animated: false)
    }

    func wireSignals() {
        MacOSClickWorkaround.onToggle(editorModeToggle, togglesActive: false) { [weak self] in
            guard let self, !self.suppressViewModeToggleChange, editorModeToggle.active else { return }
            setViewMode(.editor, animated: false)
        }
        MacOSClickWorkaround.onToggle(splitModeToggle, togglesActive: false) { [weak self] in
            guard let self, !self.suppressViewModeToggleChange, splitModeToggle.active else { return }
            setViewMode(.split, animated: false)
        }
        MacOSClickWorkaround.onToggle(previewModeToggle, togglesActive: false) { [weak self] in
            guard let self, !self.suppressViewModeToggleChange, previewModeToggle.active else { return }
            setViewMode(.preview, animated: false)
        }

        MacOSClickWorkaround.onClick(saveButton) { [weak self] in
            self?.saveDocumentNow()
        }

        editor.view.onChanged { [weak self] in
            guard let self, !self.suppressEditorChange else { return }
            discardsUnsavedChanges = false
            scheduleTypingPreviewRefresh()
            updateHeaderSubtitle()
            autosave.scheduleSave(after: autosaveDelay) { [weak self] in
                self?.saveCurrentDocument(announceSuccess: false)
            }
        }

        editor.buffer.onModifiedChanged { [weak self] in
            self?.updateHeaderSubtitle()
        }

        StyleManager.default.onDarkChanged { [weak self] in
            self?.editor.applyAutomaticStyleScheme()
            self?.refreshPreview()
        }

        // Places the divider and remembers the width the user drags to.
        _ = previewPaneDivider

        editorFormattingToolbar.scrolled.onSizeAllocate { [weak self] width, _ in
            self?.updateEditorFormattingToolbarLayout(forWidth: width)
        }

        editorScroll.verticalAdjustment.onValueChanged { [weak self] in
            self?.previewScrollSyncScheduler.requestSync()
        }

        window.onCloseRequest { [weak self] in
            self?.handleCloseRequest() ?? false
        }

        window.addKeyboardShortcut("<Ctrl>s") { [weak self] in
            self?.saveDocumentNow()
            return true
        }
        window.addKeyboardShortcut("<Ctrl><Shift>s") { [weak self] in
            self?.saveDocumentAs()
            return true
        }
        window.addKeyboardShortcut("F5") { [weak self] in
            self?.reloadFromDisk(announce: true)
            return true
        }
        // F9 / Ctrl+F / Ctrl+H / Ctrl+G are NOT wired here: they are
        // application-level actions (see SwiftyNotesLauncher's
        // installOutlineActions) that route to the focused external
        // window via AppController.focusedExternalDocumentWindow.
        // Registering them per-window too would duplicate the app
        // accelerators. F10 stays per-window because Editor↔Split is a
        // single-window concern, mirroring MainWindow.
        window.addKeyboardShortcut("F10") { [weak self] in
            self?.toggleEditorAndSplitModes()
            return true
        }

        outlineSidebar.onInsertHeadingRequest { [weak self] in
            self?.insertStarterHeadingIntoEditor()
        }
        outlineSidebar.list.onRowActivated { [weak self] row in
            guard let self else { return }
            let index = Int(row.index)
            guard let heading = outlineSidebar.heading(at: index) else { return }
            scrollToHeading(heading)
        }
        outlineSidebar.searchEntry.onSearchChanged { [weak self] in
            guard let self else { return }
            outlineSidebar.setQuery(outlineSidebar.searchEntry.text)
        }
        outlineSidebar.onToggleCollapsed { [weak self] id in
            guard let self else { return }
            outlineSidebar.toggleCollapsed(id)
            applyEditorFolding()
        }
        outlineSidebar.onDropReorder { [weak self] droppedID, targetID in
            self?.reorderOutlineSection(movingID: droppedID, beforeTargetID: targetID)
        }

        MacOSClickWorkaround.onClick(outlineToggleButton) { [weak self] in
            self?.toggleOutlineVisibility()
        }
        MacOSClickWorkaround.onClick(quickJumpButton) { [weak self] in
            self?.openCommandPalette()
        }

        if outlineScrollSpyDriver == nil {
            outlineScrollSpyDriver = makeOutlineScrollSpyDriver(onActive: { [weak self] activeID in
                self?.outlineSidebar.setActiveHeading(activeID)
            })
        }
        outlineScrollSpyDriver?.rebind(mode: viewMode)
    }

    /// Labels and tooltips for the outline / quick-jump header buttons.
    ///
    /// Separate from ``buildUI()`` so ``retranslate()`` has one place to
    /// re-read them instead of a second copy of the same four strings.
    func configureOutlineToolbarButtons() {
        outlineToggleButton.setAccessibleLabel("Toggle Outline".localized)
        outlineToggleButton.tooltipText = isOutlineVisible
            ? "Hide outline (F9)".localized
            : "Show outline (F9)".localized
        quickJumpButton.setAccessibleLabel("Quick Jump".localized)
        quickJumpButton.tooltipText = "Quick jump… (Ctrl+G)".localized
    }

    func configureActionsAndMenu() {
        window.addAction(saveAsAction)
        window.addAction(importIntoLibraryAction)
        window.addAction(revealInFolderAction)
        window.addAction(reloadAction)

        let documentSection = GMenuRef()
        documentSection.append("Save As…".localized, action: "win.save-document-as")
        documentSection.append("Import into Library…".localized, action: "win.import-document-into-library")
        documentSection.append("Reveal in Folder".localized, action: "win.reveal-document-folder")

        let menu = GMenuRef()
        menu.appendSection("Document".localized, section: documentSection)
        // Displayed title is translated; the dictionary below stays keyed by
        // the canonical English section name. Not the same list — see
        // MainWindowPreviewPane for the same pairing.
        overflowMenuSectionTitles = ["Document".localized]
        overflowMenuItemsBySection = [
            "Document": [
                "Save As…".localized,
                "Import into Library…".localized,
                "Reveal in Folder".localized,
            ],
        ]
        menuButton.setMenuModel(menu)
    }

    func configureToolbarAccessibility() {
        saveButton.setAccessibleLabel("Save File".localized)
        menuButton.setAccessibleLabel("Document Menu".localized)
        editorModeToggle.setAccessibleLabel(EditorViewMode.editor.displayName)
        splitModeToggle.setAccessibleLabel(EditorViewMode.split.displayName)
        previewModeToggle.setAccessibleLabel(EditorViewMode.preview.displayName)
        updateViewModeToggleState()
    }

    func configureToolbarTooltips() {
        saveButton.tooltipText = "Save File".localized
        menuButton.tooltipText = "Document Menu".localized
        editorModeToggle.tooltipText = "Editor only".localized
        splitModeToggle.tooltipText = "Split view".localized
        previewModeToggle.tooltipText = "Preview only".localized
        updateViewModeToggleState()
    }

    func updateWindowIdentity() {
        window.title = fileURL.lastPathComponent
        headerTitle.title = fileURL.lastPathComponent
    }

    func updateHeaderSubtitle() {
        let wordCount = editor.buffer.text.split(whereSeparator: \.isWhitespace).count
        let saveState = editor.buffer.modified ? "Unsaved changes".localized : "Saved".localized
        let wordLabel = String(format: nlocalized("%d word", "%d words", count: UInt(wordCount)), wordCount)
        // `percentEncoded: false` so the header reads
        // "/Users/me/My Notes/foo.md" instead of the URL-encoded
        // "/Users/me/My%20Notes/foo.md" when the path contains
        // spaces or other reserved characters.
        let separator = " • "
        headerTitle.subtitle = fileURL.path(percentEncoded: false) + separator + saveState + separator + wordLabel
    }

    func loadDocument(_ document: ExternalMarkdownDocument) {
        autosave.cancel()
        fileURL = document.url
        fileSnapshot = document.snapshot
        deferredExternalSnapshot = nil
        externalReloadDeferred = false
        updateWindowIdentity()
        suppressEditorChange = true
        editor.setText(document.content)
        editor.buffer.modified = false
        suppressEditorChange = false
        refreshPreview()
        applyViewMode(animated: false)
        updateHeaderSubtitle()
    }
}

@MainActor
extension ExternalDocumentWindow {
    /// Re-applies every user-visible string after the interface language
    /// changed.
    ///
    /// Same reasoning as ``MainWindow/retranslate()``: the widgets stay and
    /// the strings are re-read, so an unsaved buffer, the cursor and both
    /// scroll positions survive a language switch. Lives in this file because
    /// the `configure*` helpers it drives are private to it.
    func retranslate() {
        configureToolbarAccessibility()
        configureToolbarTooltips()
        configureViewModeToggleContent()
        configureActionsAndMenu()
        configureOutlineToolbarButtons()
        editorFormattingToolbar.retranslate()
        applyOutlineVisibility()

        editor.view.setAccessibleLabel("Markdown Editor".localized)
        preview.retranslateAccessibility()
        outlineSidebar.retranslate()
        findReplace.retranslate()
        // The picker caches its popover with the alignment wording baked in.
        tableSizePicker = nil

        updateHeaderSubtitle()
        // The outline footer counts are translated, and ``refreshPreview()``
        // debounces its render — so re-extract the outline directly rather
        // than leave one panel a beat behind the rest of the window.
        refreshOutline(markdown: editor.buffer.text, blocks: buildPreviewBlocks(for: editor.buffer.text))
        refreshPreview()
    }

    /// Applies only the preview typography from `settings` — the live
    /// fan-out target for app-wide zoom / line-spacing changes. The
    /// other runtime settings are deliberately untouched: a typography
    /// change must not restyle an open document window's editor font,
    /// theme, outline tweaks or autosave delay.
    func applyPreviewTypography(_ settings: AppSettings) {
        preview.applyTypography(
            zoomPercent: settings.previewZoomPercent,
            lineSpacingPercent: settings.previewLineSpacingPercent,
        )
    }

    // Internal (not fileprivate like most window plumbing): mirrors
    // MainWindow.applyRuntimeSettings so a future settings fan-out can
    // push live changes into open standalone windows, and tests can
    // exercise the outline-tweaks path.
    func applyRuntimeSettings(_ settings: AppSettings, shouldRefreshPreview: Bool = true) {
        editor.applySettings(settings)
        renderEmojiShortcodes = settings.renderEmojiShortcodes
        applyPreviewTypography(settings)
        outlineSidebar.applyTweaks(
            density: settings.outlineDensity,
            treeLines: settings.outlineTreeLines,
            dragHandles: settings.outlineDragHandles,
        )
        autosaveDelay = autosaveDelayOverride ?? .seconds(settings.autosaveDelaySeconds)

        let styleManager = StyleManager.default
        styleManager.colorScheme = settings.appearanceMode.externalDocumentColorScheme
        editor.applyAutomaticStyleScheme(styleManager: styleManager)

        guard shouldRefreshPreview else { return }
        refreshPreview()
    }

    // ``OutlineHosting`` requirement; here because the block builder is
    // private to this file.
    func outlineHeadings(for markdown: String) -> [Heading] {
        MarkdownOutlineExtractor.extract(markdown: markdown, blocks: buildPreviewBlocks(for: markdown))
    }
}

@MainActor
private extension ExternalDocumentWindow {
    /// Single immediate-render path: every preview paint — scheduled or
    /// direct — must also refresh the outline and the preview-search
    /// overlay, or the sidebar shows stale (or, on first load, no)
    /// headings until the next edit.
    func renderPreviewNow(blocks: [RenderedBlock], baseDirectory: URL) {
        preview.render(blocks: blocks, baseDirectory: baseDirectory)
        refreshOutline(markdown: editor.buffer.text, blocks: blocks)
        refreshPreviewSearchAfterRerender()
    }

    func refreshPreview() {
        let blocks = buildPreviewBlocks(for: editor.buffer.text)
        let baseDirectory = fileURL.deletingLastPathComponent()
        guard preview.rootScroll.root != nil else {
            previewRefreshScheduler.cancel()
            renderPreviewNow(blocks: blocks, baseDirectory: baseDirectory)
            return
        }
        schedulePreviewRefresh(blocks: blocks, baseDirectory: baseDirectory)
    }

    func scheduleTypingPreviewRefresh() {
        let text = editor.buffer.text
        let baseDirectory = fileURL.deletingLastPathComponent()
        // Always debounce through the scheduler — even in editor-only
        // mode (preview unmounted), because the render closure also
        // re-extracts the outline, and doing that synchronously per
        // keystroke is user-visible typing work. Mirrors MainWindow.
        previewRefreshScheduler.scheduleDeferred(baseDirectory: baseDirectory) { [weak self] in
            self?.buildPreviewBlocks(for: text) ?? []
        }
    }

    func buildPreviewBlocks(for markdown: String) -> [RenderedBlock] {
#if DEBUG
        previewBlockBuildCount += 1
#endif
        return previewBlockBuilder.blocks(
            for: markdown,
            darkAppearance: StyleManager.default.dark,
            renderEmojiShortcodes: renderEmojiShortcodes,
        )
    }

    func schedulePreviewRefresh(blocks: [RenderedBlock], baseDirectory: URL) {
        previewRefreshScheduler.schedule(blocks: blocks, baseDirectory: baseDirectory)
    }

    func flushPendingPreviewRefresh() {
        previewRefreshScheduler.flush()
    }

    func shouldDeferPreviewRender() -> Bool {
        MainWindow.shouldDeferPreviewRender(
            isPreviewPresented: viewMode != .editor,
            windowWidth: window.width,
            windowHeight: window.height,
            hasParent: preview.rootScroll.parent != nil,
            hasRoot: preview.rootScroll.root != nil,
            width: preview.rootScroll.width,
            height: preview.rootScroll.height,
        )
    }

    func syncPreviewScroll() {
        guard viewMode == .split, isPreviewPaneAttached else { return }
        PreviewScrollSync.sync(editor: editorScroll, preview: preview.rootScroll)
    }
}

@MainActor
private extension ExternalDocumentWindow {
    func updateViewModeToggleState() {
        suppressViewModeToggleChange = true
        editorModeToggle.active = viewMode == .editor
        splitModeToggle.active = viewMode == .split
        previewModeToggle.active = viewMode == .preview
        suppressViewModeToggleChange = false
    }

    func setViewMode(_ mode: EditorViewMode, animated: Bool) {
        guard viewMode != mode else {
            updateViewModeToggleState()
            return
        }
        viewMode = mode
        applyViewMode(animated: animated)
        if viewMode != .preview {
            MainContext.idle { [weak self] in
                self?.focusPrimaryContentIfNeeded()
            }
        }
    }

    func toggleEditorAndSplitModes() {
        let nextMode: EditorViewMode = viewMode == .editor ? .split : .editor
        setViewMode(nextMode, animated: true)
    }

    func applyViewMode(animated: Bool) {
        updateViewModeToggleState()
        stopPreviewAnimation()
        switch viewMode {
        case .editor:
            showEditorContent()
            hidePreviewPane(animated: animated)
        case .split:
            showEditorContent()
            showPreviewPane(animated: animated)
        case .preview:
            showPreviewOnlyContent()
        }
        refreshEditorFormattingToolbarLayout()
        outlineScrollSpyDriver?.rebind(mode: viewMode)
    }

    func showEditorContent() {
        guard contentHost.children().first?.opaquePointer != editorPreviewPane.opaquePointer else { return }
        if let currentChild = contentHost.children().first {
            currentChild.releaseWindowFocus()
            contentHost.remove(currentChild)
        }
        contentHost.append(editorPreviewPane)
    }

    func showPreviewOnlyContent() {
        stopPreviewAnimation()
        let isShown = contentHost.children().first?.opaquePointer == previewPaneContent.opaquePointer
        // The editor side leaves the window; focus in the preview side
        // moves with it.
        if !previewPaneContent.containsWindowFocus {
            editorPreviewPane.releaseWindowFocus()
        }
        previewPaneContent.keepingWindowFocus {
            detachPreviewPane()
            if !isShown {
                if let currentChild = contentHost.children().first {
                    contentHost.remove(currentChild)
                }
                contentHost.append(previewPaneContent)
            }
        }
        guard !isShown else { return }
        refreshPreview()
    }

    func focusPrimaryContentIfNeeded() {
        guard viewMode != .preview else { return }
        editor.focus()
    }

    func showPreviewPane(animated: Bool) {
        showEditorContent()
        previewPaneDivider.show(animated: animated)
    }

    func hidePreviewPane(animated: Bool) {
        showEditorContent()
        previewPaneDivider.hide(animated: animated)
    }

    func detachPreviewPane() {
        previewPaneDivider.detach()
    }

    func stopPreviewAnimation() {
        previewPaneDivider.stopAnimation()
    }

    private var isPreviewPaneAttached: Bool {
        previewPaneDivider.isPreviewAttached
    }

    /// The room the editor and preview share (see
    /// ``PreviewPaneDivider/roomWidth``).
    var currentPreviewContainerWidth: Int {
        previewPaneDivider.roomWidth
    }

    /// That room estimated from the window: the window less the Outline
    /// beside it.
    var estimatedPreviewContainerWidth: Int {
        let outlineWidth = currentOutlineWidth
        return max(
            editorPreviewPane.width,
            contentHost.width,
            window.width - outlineWidth,
            window.defaultWidth - outlineWidth,
        )
    }

    /// The Outline's width while shown — as allocated, or as the split view
    /// will size it before the first allocation.
    var currentOutlineWidth: Int {
        PaneLayout.outlineWidth(
            isShown: outlineSplitView.showSidebar,
            allocatedWidth: outlineSidebar.root.width,
            windowWidth: max(window.width, window.defaultWidth),
        )
    }
}

@MainActor
private extension ExternalDocumentWindow {
    func configureViewModeToggleContent() {
        setToggleContent(
            editorModeToggle,
            label: EditorViewMode.editor.displayName,
            iconName: "document-edit-symbolic",
        )
        setToggleContent(
            splitModeToggle,
            label: EditorViewMode.split.displayName,
            iconName: "view-dual-symbolic",
        )
        setToggleContent(
            previewModeToggle,
            label: EditorViewMode.preview.displayName,
            iconName: "text-x-generic-symbolic",
        )
    }

    func applyEditorFormatting(_ action: MarkdownFormattingAction) {
        if action == .table {
            presentTableSizePicker()
            return
        }
        editor.applyFormatting(action)
    }
}

@MainActor
extension ExternalDocumentWindow {
    /// Keyboard-accelerator entry point for the formatting actions; see
    /// `MainWindow.performFormattingShortcut(_:)` for why preview mode is
    /// excluded.
    func performFormattingShortcut(_ action: MarkdownFormattingAction) {
        guard viewMode != .preview else { return }
        applyEditorFormatting(action)
    }
}

@MainActor
private extension ExternalDocumentWindow {
    func presentTableSizePicker() {
        guard let button = editorFormattingToolbar.buttons[.table] else { return }
        let picker = ensureTableSizePicker()
        picker.popover.present(from: button)
    }

    private func ensureTableSizePicker() -> TableSizePicker {
        if let picker = tableSizePicker { return picker }
        let picker = TableSizePicker()
        picker.onSelect = { [weak self] rows, cols, alignments in
            self?.editor.insertTable(rows: rows, cols: cols, alignments: alignments)
        }
        tableSizePicker = picker
        return picker
    }

    func updateEditorFormattingToolbarLayout(forWidth width: Int) {
        editorFormattingToolbar.updateLayout(
            forWidth: width,
            fallbackThreshold: MainWindow.editorFormattingCompactWidthThreshold,
        )
    }

    func refreshEditorFormattingToolbarLayout() {
        updateEditorFormattingToolbarLayout(forWidth: resolvedEditorFormattingToolbarWidth())
    }

    private func setToggleContent(_ toggle: ToggleButton, label: String, iconName: String) {
        toggle.child = ToolbarButtonContent.make(
            configuration: ToolbarButtonContentConfiguration(
                primaryText: label,
                iconName: iconName,
                prefersCompactLabel: false,
                hidesLabelWhenCompact: false,
            ),
            isCompact: false,
        )
    }

    private func resolvedEditorFormattingToolbarWidth() -> Int {
        if viewMode == .split {
            return previewPaneDivider.editorWidth(forRoom: currentPreviewContainerWidth)
        }

        let allocatedWidth = max(
            editorFormattingToolbar.scrolled.width,
            editorContent.width,
            editorPreviewPane.width,
            contentHost.width,
        )
        if allocatedWidth > 0 {
            return allocatedWidth
        }
        return currentPreviewContainerWidth
    }
}

extension ExternalDocumentWindow: UnsavedChangesHolder {
    /// `true` keeps the window open.
    func handleCloseRequest() -> Bool {
        guard saveBeforeClosing(orDiscardThen: { [weak self] in self?.window.close() }) else { return true }
        stopExternalChangeMonitor()
        previewScrollSyncScheduler.cancel()
        return false
    }

    func saveBeforeClosing(orDiscardThen proceed: @escaping @MainActor () -> Void) -> Bool {
        autosave.cancel()
        // An untouched file is left alone: writing it anyway brought deleted
        // files back.
        if discardsUnsavedChanges || !editor.buffer.modified || saveDocument(to: fileURL, successMessage: nil) {
            return true
        }
        guard activeUnsavedChangesDialog == nil else { return false }
        activeUnsavedChangesDialog = UnsavedChangesDialog.present(
            over: window,
            error: lastSaveError,
            saveElsewhereLabel: "Save As…".localized,
            onSaveElsewhere: { [weak self] in self?.saveDocumentAs() },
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

@MainActor
private extension ExternalDocumentWindow {
    func saveDocumentNow() {
        saveCurrentDocument(announceSuccess: true)
        autosave.cancel()
    }

    /// A click on a task-list checkbox in the preview. It is an edit like any
    /// other: the change handler refreshes the preview and saves.
    func handleTaskCheckboxToggle(at taskIndex: Int) {
        editor.replaceTextUndoably(TaskListToggle.toggle(in: editor.buffer.text, atTaskIndex: taskIndex))
    }

    func saveCurrentDocument(announceSuccess: Bool) {
        _ = saveDocument(
            to: fileURL,
            successMessage: announceSuccess ? "File saved".localized : nil,
        )
    }

    @discardableResult
    func saveDocument(to targetURL: URL, successMessage: String?) -> Bool {
        do {
            let savedDocument = try ExternalMarkdownDocumentStore.save(
                content: editor.buffer.text,
                to: targetURL,
            )
            fileURL = savedDocument.url
            fileSnapshot = savedDocument.snapshot
            deferredExternalSnapshot = nil
            externalReloadDeferred = false
            editor.buffer.modified = false
            updateWindowIdentity()
            refreshPreview()
            updateHeaderSubtitle()
            if let successMessage {
                toastOverlay.showPlainToast(successMessage)
            }
            applyDeferredExternalReloadIfPossible()
            return true
        } catch {
            handleSaveFailure(error)
            return false
        }
    }

    func handleSaveFailure(_ error: Error) {
        lastSaveError = error
        toastOverlay.showPlainToast(String(format: "Could not save file: %@".localized, error.localizedDescription))
        updateHeaderSubtitle()
    }

    func saveDocumentAs() {
        let dialog = FileDialog()
        dialog.title = "Save Markdown File As".localized
        dialog.modal = true
        dialog.acceptLabel = "Save".localized
        dialog.initialName = fileURL.lastPathComponent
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
                    heading: "Could not open save dialog".localized,
                    body: error.message,
                )
                return
            }
            guard let path else { return }
            let savedURL = URL(fileURLWithPath: path)
            if saveDocument(
                to: savedURL,
                successMessage: String(format: "Saved as %@".localized, savedURL.lastPathComponent),
            ) {
                autosave.cancel()
            }
        }
    }

    func importCurrentDocumentIntoLibrary() {
        if editor.buffer.modified {
            guard saveDocument(to: fileURL, successMessage: nil) else { return }
            autosave.cancel()
        }

        do {
            let importedNote = try importIntoLibrary(fileURL)
            toastOverlay.showPlainToast(String(format: "Imported %@ into library".localized, MathInlineText.readable(importedNote.title)))
        } catch {
            presentError(
                heading: "Could not import file into library".localized,
                body: error.localizedDescription,
            )
        }
    }

    func revealDocumentInFolder() {
        do {
            try directoryOpener(fileURL.deletingLastPathComponent())
        } catch {
            presentError(
                heading: "Could not open containing folder".localized,
                body: error.localizedDescription,
            )
        }
    }

    func reloadFromDisk(announce: Bool, forceDiscardingUnsavedChanges: Bool = false) {
        if editor.buffer.modified, !forceDiscardingUnsavedChanges {
            if !externalReloadDeferred {
                externalReloadDeferred = true
                toastOverlay.showPlainToast(
                    "File changed on disk. Save or reload to sync.".localized,
                    button: "Reload".localized,
                ) { [weak self] in
                    self?.reloadFromDisk(announce: true, forceDiscardingUnsavedChanges: true)
                }
            }
            return
        }

        do {
            let document = try ExternalMarkdownDocumentStore.load(from: fileURL)
            loadDocument(document)
            if announce {
                toastOverlay.showPlainToast("File reloaded from disk".localized)
            }
        } catch {
            presentError(
                heading: "Could not reload file".localized,
                body: error.localizedDescription,
            )
        }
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
            let latestSnapshot = try ExternalMarkdownDocumentStore.snapshot(of: fileURL)
            reportedExternalCheckFailure = false
            guard latestSnapshot != fileSnapshot else {
                applyDeferredExternalReloadIfPossible()
                return
            }

            if editor.buffer.modified {
                deferredExternalSnapshot = latestSnapshot
                if !externalReloadDeferred {
                    externalReloadDeferred = true
                    toastOverlay.showPlainToast(
                        "File changed on disk. Save or reload to sync.".localized,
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
            toastOverlay.showPlainToast("Could not inspect markdown file".localized)
        }
    }

    func applyDeferredExternalReloadIfPossible() {
        guard deferredExternalSnapshot != nil, !editor.buffer.modified else { return }
        reloadFromDisk(announce: true, forceDiscardingUnsavedChanges: true)
    }

    func presentError(heading: String, body: String) {
        let dialog = AlertDialog(heading: heading, body: body)
        dialog.addResponse("ok", label: "OK".localized)
        dialog.defaultResponse = "ok"
        dialog.closeResponse = "ok"
        dialog.present(window)
    }
}

#if DEBUG
    @MainActor
    extension ExternalDocumentWindow {
        var debugViewMode: EditorViewMode {
            viewMode
        }

        /// The preview width the window remembers for Split mode.
        var debugPreferredPreviewWidth: Int {
            preferredPreviewWidth
        }

        /// The room the divider measures (see ``PreviewPaneDivider/roomWidth``).
        var debugPreviewRoomWidth: Int {
            currentPreviewContainerWidth
        }

        /// Routes through the real transition (`setViewMode`) so tests
        /// exercise pane reparenting, toggle sync, and the scroll-spy
        /// rebind — never the raw stored property.
        func debugSetViewMode(_ mode: EditorViewMode) {
            setViewMode(mode, animated: false)
        }

        func debugFocusEditor() {
            editor.focus()
        }

        var debugEditorText: String {
            editor.buffer.text
        }

        var debugEditorModified: Bool {
            editor.buffer.modified
        }

        /// The persistent translated chrome, matching
        /// ``MainWindow/debugLocalizedChrome`` so both windows' retranslation
        /// can be asserted the same way.
        var debugLocalizedChrome: [String: String] {
            var chrome: [String: String] = [
                "headerSubtitle": headerTitle.subtitle,
                "outlineFilterPlaceholder": outlineSidebar.searchEntry.placeholderText ?? "",
                "outlineFooter": outlineSidebar.footerLabel.text,
                "outlineToggleTooltip": outlineToggleButton.tooltipText ?? "",
                "quickJumpTooltip": quickJumpButton.tooltipText ?? "",
                "findPlaceholder": findReplaceBar.findEntry.placeholderText ?? "",
                "replaceAllLabel": findReplaceBar.replaceAllButton.label ?? "",
                "formatBoldTooltip": editorFormattingToolbar.buttons[.bold]?.tooltipText ?? "",
                "saveTooltip": saveButton.tooltipText ?? "",
                // This window retranslates the same accessible labels, so it
                // guards them too — otherwise dropping those calls here stays
                // invisible while the identical bug in MainWindow is caught.
                "a11y.editor": editor.view.accessibleLabel ?? "",
                "a11y.preview": preview.rootScroll.accessibleLabel ?? "",
                "a11y.outlineList": outlineSidebar.list.accessibleLabel ?? "",
                "a11y.outlineSidebar": outlineSidebar.root.accessibleLabel ?? "",
                "a11y.outlineFilter": outlineSidebar.searchEntry.accessibleLabel ?? "",
                "a11y.outlineToggle": outlineToggleButton.accessibleLabel ?? "",
                "a11y.quickJump": quickJumpButton.accessibleLabel ?? "",
                "a11y.save": saveButton.accessibleLabel ?? "",
            ]
            for (index, title) in overflowMenuSectionTitles.enumerated() {
                chrome["menuSection.\(index)"] = title
            }
            for (section, items) in overflowMenuItemsBySection {
                for (index, item) in items.enumerated() {
                    chrome["menuItem.\(section).\(index)"] = item
                }
            }
            return chrome
        }

        var debugOverflowMenuSectionTitles: [String] {
            overflowMenuSectionTitles
        }

        var debugOverflowMenuItemsBySection: [String: [String]] {
            overflowMenuItemsBySection
        }

        var debugPreviewText: String {
            previewRefreshScheduler.flush()
            previewRefreshScheduler.cancel()
            if preview.debugTopLevelWidgetCount == 0 {
                let blocks = buildPreviewBlocks(for: editor.buffer.text)
                renderPreviewNow(blocks: blocks, baseDirectory: fileURL.deletingLastPathComponent())
            }
            return preview.plainText
        }

        var debugPreviewBlockBuildCount: Int {
            previewBlockBuildCount
        }

        func debugSetEditorText(_ text: String) {
            editor.buffer.text = text
        }

        func debugSelectEditorRange(_ range: Range<Int>) {
            editor.select(range: range)
        }

        /// Drives ``handleReturn`` the way the editor's Return key handler
        /// would, so the continuation behaviour is testable without a real
        /// key event. Returns whether the line was a continuable one.
        func debugPressReturn(softBreak: Bool = false) -> Bool {
            editor.handleReturn(softBreak: softBreak)
        }

        var debugEditorCaret: Int {
            editor.selectedRange().lowerBound
        }

        func debugPollForExternalChanges() {
            pollForExternalChanges()
        }
    }
#endif
