import Adwaita
import Foundation
import MathEngine

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

private enum ExternalDocumentOpenError: LocalizedError {
    case unsupportedLocation(URL)

    var errorDescription: String? {
        switch self {
        case .unsupportedLocation:
            "Swifty Notes can only open local markdown files.".localized
        }
    }
}

@MainActor
final class AppController {
    private let stateStore: WorkspaceStateStore
    private let appSettingsStore: AppSettingsStore
    private let allowsWindowPresentation: Bool
    private let launchOptions: AppLaunchOptions
    private let quitApplication: @MainActor () -> Void
    fileprivate(set) var mainWindow: MainWindow?
    private var externalDocumentWindows: [ObjectIdentifier: ExternalDocumentWindow] = [:]

    /// Activity probe, injectable so tests can simulate a focused
    /// window — `gtk_window_is_active` needs a real window manager and
    /// is always false under headless test runs.
    var windowActivityProbe: (ExternalDocumentWindow) -> Bool = { $0.isWindowActive }

    /// GTK guarantees at most one active toplevel per display, so this
    /// matches at most one window regardless of dictionary order.
    var focusedExternalDocumentWindow: ExternalDocumentWindow? {
        externalDocumentWindows.values.first { [windowActivityProbe] in windowActivityProbe($0) }
    }

    /// The window that should receive app-level outline / find
    /// shortcuts: the focused standalone document window if any,
    /// otherwise the notes-library window.
    var activeShortcutHost: GlobalShortcutHost? {
        focusedExternalDocumentWindow ?? mainWindow
    }

    init(
        stateStore: WorkspaceStateStore = WorkspaceStateStore(),
        appSettingsStore: AppSettingsStore = AppSettingsStore(),
        allowsWindowPresentation: Bool = true,
        launchOptions: AppLaunchOptions = AppLaunchOptions(forceUpdateAvailable: false, passthroughArguments: []),
        quitApplication: @escaping @MainActor () -> Void = { Application.current?.quit() },
    ) {
        self.stateStore = stateStore
        self.appSettingsStore = appSettingsStore
        self.allowsWindowPresentation = allowsWindowPresentation
        self.launchOptions = launchOptions
        self.quitApplication = quitApplication
    }

    /// Saves every window and quits. Quitting destroys the windows without a
    /// close request, so nothing else would save them. A window that cannot
    /// save comes to the front and asks; quitting goes on if the user discards.
    func requestQuit() {
        let windows: [any UnsavedChangesHolder] = Array(externalDocumentWindows.values) + (mainWindow.map { [$0] } ?? [])
        for window in windows {
            guard window.saveBeforeClosing(orDiscardThen: { [weak self] in self?.requestQuit() }) else {
                if allowsWindowPresentation {
                    window.presentForUnsavedChanges()
                }
                return
            }
        }
        mainWindow?.persistWorkspaceState()
        quitApplication()
    }

    /// Re-applies the reading direction that `gtk_init` discarded.
    ///
    /// Only the direction: `gtk_init` reads its own translation of
    /// `default:LTR` to pick a default and overwrites anything set before it
    /// ran. The *language* needs nothing here — swift-adwaita exports the
    /// locale it escapes to, so `gtk_init`'s `setlocale(LC_ALL, "")` keeps it
    /// — and re-applying it could not have helped anyway: GLib latches
    /// "not translated" on the first `g_dgettext`, which GTK itself makes
    /// during initialization, and nothing after that reaches the decision.
    ///
    /// Called before the first window is built, so an RTL interface comes up
    /// mirrored rather than flipping after the fact.
    func applyInterfaceLanguageAfterGtkInit() {
        applyInterfaceDirection(for: currentAppSettings().appLanguage)
    }

    func activate(app: Application) {
        applyInterfaceLanguageAfterGtkInit()

        if let mainWindow {
            if allowsWindowPresentation {
                mainWindow.present()
            }
            return
        }

        let workspaceState = (try? stateStore.load()) ?? .default
        let appSettings = currentAppSettings()
        let window = MainWindow(
            application: app,
            state: AppState(persistedState: workspaceState),
            stateStore: stateStore,
            repository: NotesRepository(
                notesDirectory: appSettings.resolvedNotesDirectory(),
            ),
            renderer: MarkdownRenderer(),
            autosave: AutosaveCoordinator(),
            appSettingsStore: appSettingsStore,
            appSettings: appSettings,
            forceUpdateAvailable: launchOptions.forceUpdateAvailable,
            openExternalDocumentHandler: { [weak self, weak app] fileURL in
                guard let self, let app else { return }
                try openExternalDocument(at: fileURL, application: app)
            },
            onLanguageChanged: { [weak self] in
                self?.retranslateExternalDocumentWindows()
            },
        )
        window.window.onDestroy { [weak self] in
            self?.releaseMainWindow()
        }
        mainWindow = window
        // The main window persists app settings; the standalone document
        // windows belong to the launcher, so it receives the saved settings
        // and fans the preview typography out to every open external window
        // itself.
        window.appSettingsDidChange = { [weak self] settings in
            guard let self else { return }
            for externalWindow in self.externalDocumentWindows.values {
                externalWindow.applyPreviewTypography(settings)
            }
        }
        if allowsWindowPresentation {
            window.present()
        }
    }

    func releaseMainWindow() {
        mainWindow = nil
    }

    /// Standalone document windows belong to the launcher, not to the main
    /// window, so the interface-language change reaches them from here.
    func retranslateExternalDocumentWindows() {
        for window in externalDocumentWindows.values {
            window.retranslate()
        }
    }

    private func currentAppSettings() -> AppSettings {
        let loaded = (try? appSettingsStore.load()) ?? .default
        let normalized = loaded.normalizedAgainstFilesystem()
        if normalized != loaded {
            // Persist the recovery so the user doesn't see the
            // missing-folder errors on every launch. Best-effort; if the
            // save fails we still hand back the in-memory normalized
            // settings so the rest of startup uses a valid notes folder.
            try? appSettingsStore.save(normalized)
        }
        return normalized
    }

    func openDocuments(at fileURLs: [URL], application: Application) {
        guard !fileURLs.isEmpty else {
            activate(app: application)
            return
        }

        // This path never reaches `activate`, so the direction gtk_init
        // discarded has to be re-applied here too — an external document
        // opened straight from a file manager came up unmirrored.
        applyInterfaceLanguageAfterGtkInit()

        for fileURL in fileURLs {
            do {
                try openExternalDocument(at: fileURL, application: application)
            } catch {
                presentOpenDocumentError(error, for: fileURL, application: application)
            }
        }
    }

    private func openExternalDocument(at fileURL: URL, application: Application) throws {
        let standardizedURL = try normalizedExternalDocumentURL(from: fileURL)
        if let existingWindow = externalDocumentWindows.values.first(where: { $0.fileURL == standardizedURL }) {
            if allowsWindowPresentation {
                existingWindow.present()
            }
            return
        }

        let externalWindow = try ExternalDocumentWindow(
            application: application,
            fileURL: standardizedURL,
            renderer: MarkdownRenderer(),
            autosave: AutosaveCoordinator(),
            appSettings: currentAppSettings(),
            importIntoLibrary: { [weak self] fileURL in
                guard let self else { throw CocoaError(.userCancelled) }
                return try importExternalDocumentIntoLibrary(from: fileURL)
            },
        )
        externalWindow.window.onDestroy { [weak self, weak externalWindow] in
            guard let self, let externalWindow else { return }
            externalDocumentWindows.removeValue(forKey: ObjectIdentifier(externalWindow))
        }
        // A Ctrl+scroll zoom here is an app-wide preference, so persist it
        // like the main window does and let every open preview see the new
        // step — this window's own preview included.
        externalWindow.preview.previewZoomChangeHandler = { [weak self] newZoom in
            guard let self else { return }
            if let mainWindow = self.mainWindow {
                var settings = mainWindow.appSettings
                settings.previewZoomPercent = newZoom
                _ = try? mainWindow.updateAppSettings(settings)
                return
            }
            // No main window (file-open launch): the settings store is the
            // source of truth — persist the new zoom there and restyle
            // every open external window.
            var settings = self.currentAppSettings()
            settings.previewZoomPercent = newZoom
            try? self.appSettingsStore.save(settings)
            for window in self.externalDocumentWindows.values {
                window.applyPreviewTypography(settings)
            }
        }
        externalDocumentWindows[ObjectIdentifier(externalWindow)] = externalWindow
        if allowsWindowPresentation {
            externalWindow.present()
        }
    }

    private func importExternalDocumentIntoLibrary(from fileURL: URL) throws -> Note {
        let repository = NotesRepository(notesDirectory: currentAppSettings().resolvedNotesDirectory())
        let importedNote = try repository.importNote(from: fileURL)
        mainWindow?.pollForExternalChanges()
        return importedNote
    }

    private func normalizedExternalDocumentURL(from fileURL: URL) throws -> URL {
        guard fileURL.isFileURL else {
            throw ExternalDocumentOpenError.unsupportedLocation(fileURL)
        }
        return fileURL.standardizedFileURL
    }

    private func presentOpenDocumentError(_ error: Error, for fileURL: URL, application: Application) {
        let body = """
        \(displayLocation(for: fileURL))

        \(error.localizedDescription)
        """

        if let mainWindow {
            mainWindow.present()
            mainWindow.presentError(heading: "Could not open markdown file".localized, body: body)
            return
        }

        activate(app: application)
        mainWindow?.presentError(heading: "Could not open markdown file".localized, body: body)
    }

    private func displayLocation(for fileURL: URL) -> String {
        if fileURL.isFileURL {
            return fileURL.standardizedFileURL.path(percentEncoded: false)
        }
        return fileURL.absoluteString
    }
}

public enum SwiftyNotesLauncher {
    @MainActor
    public static func run(arguments: [String] = Array(CommandLine.arguments.dropFirst())) -> Never {
        ensureRuntimeResourcePathsForUnbundledMacOSIfNeeded()
        let catalogueReachable = initializeLocalization(language: storedInterfaceLanguage())
        MainContext.silenceSpuriousScrollbarWarnings()
        if let cliResult = NotesCLI.runIfRequested(arguments: arguments) {
            if !cliResult.stdout.isEmpty, let data = cliResult.stdout.data(using: .utf8) {
                FileHandle.standardOutput.write(data)
            }
            if !cliResult.stderr.isEmpty, let data = cliResult.stderr.data(using: .utf8) {
                FileHandle.standardError.write(data)
            }
            exit(cliResult.exitCode)
        }
        // The GUI only (the CLI draws no formulas). It sets an environment
        // variable, so it has to run before GTK starts any thread.
        MathRenderer.configureTextFallbackFont()

        // Only the GUI path reports this. `initializeLocalization` runs before
        // command dispatch, so warning there would prepend a line to the stderr
        // of every `swiftynotes cli` invocation — enough to break a script that
        // merges the streams and parses the JSON.
        //
        // Written straight to fd 2 rather than through
        // `FileHandle.standardError.write`, which traps on a write error in
        // corelibs — a closed or broken fd 2 would then abort startup on the
        // one path documented as non-fatal. (`stderr` the FILE* is a mutable
        // global and not concurrency-safe to reference.)
        for diagnostic in [
            catalogueReachable ? nil : missingCatalogueDiagnostic(localeDirectory: localeDirectoryPath()),
            // The other half of a silently English interface: the catalogue is
            // installed and reachable, but the machine has no locale for
            // gettext to honour a language under.
            untranslatableLocaleDiagnostic(),
        ].compactMap({ $0 }) {
            let line = diagnostic + "\n"
            line.withCString { _ = write(2, $0, strlen($0)) }
        }

        let launchOptions = AppLaunchOptions.parse(arguments: arguments)
        let environment = ProcessInfo.processInfo.environment
        let app = Application(
            id: resolveApplicationID(
                override: environment["SWIFTY_NOTES_APP_ID"],
                env: environment,
            ),
            flags: resolveApplicationFlags(env: environment),
        )
        let appController = AppController(launchOptions: launchOptions)
        installQuitAction(on: app, controller: appController)
        installOutlineActions(on: app, controller: appController)
        installFormattingActions(on: app, controller: appController)

        app.onActivate {
            appController.activate(app: app)
        }
        app.onOpen { fileURLs, _ in
            appController.openDocuments(at: fileURLs, application: app)
        }

        let processArguments = [CommandLine.arguments.first ?? "swiftynotes"] + launchOptions.passthroughArguments
        app.run(arguments: processArguments)
        exit(0)
    }

    /// Resolves the GApplication identifier to register on the session bus.
    ///
    /// Honors an explicit ``SWIFTY_NOTES_APP_ID`` override and otherwise
    /// returns ``AppIdentity.identifier`` — the canonical reverse-DNS app
    /// id used everywhere (Flatpak, native, snap). Snap-specific name
    /// shaping is intentionally not done here; instead, see
    /// ``resolveApplicationFlags(env:)`` which adds ``.nonUnique`` under
    /// strict-confined Snap so the id is never bound on the bus at all.
    static func resolveApplicationID(override: String?, env _: [String: String]) -> String {
        if let override = override?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return override
        }
        return AppIdentity.identifier
    }

    /// Picks ``ApplicationFlags`` based on the process environment.
    ///
    /// Strict-confined Snap installs cannot own a session-bus name —
    /// snapd's default AppArmor profile permits no ``dbus (bind)`` rules
    /// on the session bus other than tray-icon names. Trying to register
    /// a GApplication id there aborts startup with ``AccessDenied: ...
    /// due to AppArmor policy``. Adding ``.nonUnique`` skips the bus
    /// registration entirely, at the cost of single-instance behavior in
    /// the Snap build only — a second launch spawns a second process
    /// instead of focusing the running one. Flatpak and native installs
    /// keep the default behavior. Same approach the Actioneer snap uses.
    static func resolveApplicationFlags(env: [String: String]) -> ApplicationFlags {
        var flags: ApplicationFlags = .handlesOpen
        let snapInstance = env["SNAP_INSTANCE_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapName = env["SNAP_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let snap = env["SNAP"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if (snapInstance?.isEmpty == false) || (snapName?.isEmpty == false) || (snap?.isEmpty == false) {
            flags.insert(.nonUnique)
        }
        return flags
    }

    /// Registers `app.toggle-outline` (bound to F9) and
    /// `app.quick-jump` (bound to `<Primary>g`) at the GApplication
    /// level. Same pattern as ``installQuitAction``: lifting the
    /// shortcuts off the per-window keyboard map lets them surface in
    /// the macOS Apple menu and fire across every window (main note
    /// window + external document windows + Settings) without each
    /// having to wire them up locally.
    @MainActor
    // Outline + find/replace live on the GApplication action map (not
    // per-window shortcuts) so they light up the standard Cocoa Edit
    // menu items on macOS and fire from any pane focus on Linux. Each
    // action routes to `activeShortcutHost` — the focused standalone
    // document window when one is in front, else the library window.
    private static func installOutlineActions(on app: Application, controller: AppController) {
        let toggle = SimpleAction(name: "toggle-outline") { [weak controller] in
            controller?.activeShortcutHost?.toggleOutlineVisibility()
        }
        app.addAction(toggle)
        installAccelerator("F9", forAction: "app.toggle-outline", on: app)

        let quickJump = SimpleAction(name: "quick-jump") { [weak controller] in
            controller?.activeShortcutHost?.openCommandPalette()
        }
        app.addAction(quickJump)
        installAccelerator("<Primary>g", forAction: "app.quick-jump", on: app)

        let find = SimpleAction(name: "find") { [weak controller] in
            controller?.activeShortcutHost?.openFindBar(mode: .find)
        }
        app.addAction(find)
        installAccelerator("<Primary>f", forAction: "app.find", on: app)

        let findReplace = SimpleAction(name: "find-replace") { [weak controller] in
            controller?.activeShortcutHost?.openFindBar(mode: .replace)
        }
        app.addAction(findReplace)
        installAccelerator("<Primary>h", forAction: "app.find-replace", on: app)
    }

    /// Registers one `app.format-…` action per formatting action and binds
    /// the accelerators from ``MarkdownFormattingAction/accelerator``.
    /// Application-level for the same reason as the outline actions: they
    /// route to `activeShortcutHost`, so the main window and a focused
    /// standalone document window both answer them.
    @MainActor
    static func installFormattingActions(on app: Application, controller: AppController) {
        for formatting in MarkdownFormattingAction.allCases {
            let action = SimpleAction(name: formatting.shortcutActionName) { [weak controller] in
                controller?.activeShortcutHost?.performFormattingShortcut(formatting)
            }
            app.addAction(action)
            if let accelerator = formatting.accelerator {
                installAccelerator(accelerator, forAction: "app.\(formatting.shortcutActionName)", on: app)
            }
        }
    }

    @MainActor
    private static func installAccelerator(_ accel: String, forAction action: String, on app: Application) {
        app.setAccelerators([accel], for: action)
    }

    /// Registers an `app.quit` GAction on the GApplication and binds
    /// `<Primary>q` (Cmd+Q on macOS, Ctrl+Q on Linux) to it. Doing this
    /// at the GApplication level — instead of per-window
    /// `addKeyboardShortcut` — lights up the standard "Quit Swifty
    /// Notes" item in the Cocoa Apple menu (GTK's macOS backend bridges
    /// it to `app.quit` automatically) and lets the shortcut fire even
    /// when no swift-adwaita-managed window has focus.
    @MainActor
    private static func installQuitAction(on app: Application, controller: AppController) {
        let quitAction = SimpleAction(name: "quit") { [weak controller] in
            controller?.requestQuit()
        }
        app.addAction(quitAction)

        app.setAccelerators(["<Primary>q"], for: "app.quit")
    }

    /// On macOS, GTK/GLib's resource discovery walks `XDG_DATA_DIRS` to
    /// find `glib-2.0/schemas/gschemas.compiled` and the icon themes.
    /// The bundled `.app` entry sets this from `Bundle.main.resourcePath`
    /// before calling `run`; the SwiftPM `swift run swiftynotes` entry
    /// doesn't, which means `g_settings_new(...)` aborts the process
    /// with `No GSettings schemas are installed on the system` the
    /// moment any GTK widget that needs a schema is created — most
    /// visibly `GtkFileChooserNative` (Settings → Browse).
    ///
    /// Merging (not replacing) is important: Ghostty / iTerm export
    /// their own `XDG_DATA_DIRS` from `~/.zshrc` (`/usr/local/share`,
    /// terminal-bundled paths, …) which contain *no* GLib schemas, so
    /// a "set only when unset" guard would silently skip exactly the
    /// case that broke this user's Settings → Browse. Mirror what
    /// swift-adwaita's `DemoAppLib.ensureHomebrewSchemasOnPath` does:
    /// prepend brew's share dir(s) if they aren't already in the path.
    private static func ensureRuntimeResourcePathsForUnbundledMacOSIfNeeded() {
        #if os(macOS)
        let env = ProcessInfo.processInfo.environment
        let candidates = ["/opt/homebrew/share", "/usr/local/share"]
            .filter { FileManager.default.fileExists(atPath: "\($0)/glib-2.0/schemas/gschemas.compiled") }
        guard !candidates.isEmpty else { return }
        let existing = env["XDG_DATA_DIRS"] ?? ""
        let parts = existing.split(separator: ":").map(String.init)
        let missing = candidates.filter { !parts.contains($0) }
        guard !missing.isEmpty else { return }
        let combined = (missing + parts).joined(separator: ":")
        setenv("XDG_DATA_DIRS", combined, 1)
        #endif
    }

    /// The interface language recorded in settings.
    ///
    /// Read before anything is drawn and before command dispatch: the CLI
    /// reports its errors through the same catalogue, so `swiftynotes cli`
    /// has to honour the picker too. Best-effort — an unreadable settings
    /// file just means the session locale wins, which is the old behaviour.
    @MainActor
    private static func storedInterfaceLanguage() -> AppLanguage {
        ((try? AppSettingsStore().load()) ?? .default).appLanguage
    }

}

#if DEBUG
    extension AppController {
        var debugHasMainWindow: Bool {
            mainWindow != nil
        }

        var debugMainWindow: MainWindow? {
            mainWindow
        }

        func debugExternalDocumentWindow(for fileURL: URL) -> ExternalDocumentWindow? {
            let standardizedURL = fileURL.standardizedFileURL
            return externalDocumentWindows.values
                .first(where: { $0.fileURL == standardizedURL })
        }

        var debugExternalDocumentFileURLs: [URL] {
            externalDocumentWindows.values
                .map(\.fileURL)
                .sorted { $0.path(percentEncoded: false) < $1.path(percentEncoded: false) }
        }

        func debugExternalWindowIdentifier(for fileURL: URL) -> ObjectIdentifier? {
            debugExternalDocumentWindow(for: fileURL).map(ObjectIdentifier.init)
        }
    }
#endif
