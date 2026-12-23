import Adwaita
import CAdwaita
import CSpelling
import Foundation

@MainActor
struct MarkdownEditor {
    let view: SourceView
    let buffer: SourceBuffer
    private let fontStyle = EditorFontStyle()
    private(set) var currentFontSize = AppSettings.defaultEditorFontSize
    /// `nil` if libspelling-1 reports no spell-check provider on this
    /// system (no Enchant backends, no dictionaries) — the editor still
    /// works, it just won't underline misspellings.
    let spellChecking: SpellChecking?
    /// The checker was given a language other than the system's.
    private var hasChosenLanguage = false
    /// Pointer to the GtkTextTag that libspelling treats as "skip these
    /// ranges". We apply it to fenced code blocks and inline backtick
    /// spans so the spell-checker leaves them alone. `nil` when no
    /// spell-checker is available — there's no point maintaining the
    /// tag in that case. Stored as a raw pointer because creating /
    /// applying the tag goes through a CSpelling C helper to dodge the
    /// duplicate-`GtkTextTag` issue we have between CAdwaita and
    /// CSpelling Clang modules.
    private let noSpellTagPointer: UnsafeMutableRawPointer?

    init() {
        if let language = SourceLanguages.manager.language(id: .markdown) {
            buffer = SourceBuffer(language: language)
        } else {
            buffer = SourceBuffer()
        }
        buffer.highlightSyntax = true
        buffer.highlightMatchingBrackets = true
        buffer.enableUndo = true
        buffer.styleScheme = SourceStyleSchemeManager.default.preferredScheme()

        view = SourceView(buffer: buffer)
        view.showLineNumbers = true
        view.highlightCurrentLine = true
        view.autoIndent = true
        view.insertSpacesInsteadOfTabs = true
        view.showRightMargin = true
        view.rightMarginPosition = 80
        view.tabWidth = 4
        view.wrapMode = .wordChar
        view.monospace = true
        view.leftMargin = 8
        view.rightMargin = 8
        view.topMargin = 8
        view.bottomMargin = 8
        view.setAccessibleLabel("Markdown Editor".localized)
        view.addCSSClass(fontStyle.cssClass)
        let checker = SpellChecking(view: view, buffer: buffer)
        spellChecking = checker
        if checker != nil {
            // libspelling treats any text inside this tag's ranges as
            // off-limits for spell-check. Markdown grammars don't apply
            // the tag themselves, so we maintain it ourselves on every
            // buffer change. Capture local references so the onChanged
            // closure doesn't try to escape `self` (this is a struct).
            let scopedBuffer = buffer
            let bufferPointer = UnsafeMutableRawPointer(scopedBuffer.opaquePointer)
            let tagPointer = swifty_notes_spelling_create_no_spell_tag(bufferPointer)
            noSpellTagPointer = tagPointer
            // Weakly: the handler belongs to the buffer, and would keep it
            // (and its undo history) alive after the window is gone.
            scopedBuffer.onChanged { [weak scopedBuffer] in
                guard let scopedBuffer else { return }
                Self.refreshNoSpellTags(buffer: scopedBuffer, bufferPointer: bufferPointer, tagPointer: tagPointer)
            }
        } else {
            noSpellTagPointer = nil
        }
        // List/quote/table continuation on Return (#34). GtkTextView's own key
        // controller eats Return in the bubble phase, so a capture-phase
        // controller is the only place we can turn it into a continuation before
        // GTK inserts its plain newline. handleReturn returns false for ordinary
        // lines so the default path (and its auto-indent) still runs.
        let returnKeyController = EventControllerKey()
        returnKeyController.propagationPhase = .capture
        let returnControllerPointer = returnKeyController.opaquePointer
        let returnTextViewPointer = UnsafeMutablePointer<GtkTextView>(view.opaquePointer)
        returnKeyController.onKeyPressed { [scopedBuffer = buffer] keyval, _, modifiers in
            // Rewriting the buffer ourselves goes around `editable = false`.
            guard gtk_text_view_get_editable(returnTextViewPointer) != 0 else { return false }
            return MarkdownEditor.handleReturnKey(
                keyval: keyval,
                modifiers: modifiers.rawValue,
                buffer: scopedBuffer,
                inputMethodConsumes: {
                    gtk_text_view_im_context_filter_keypress(
                        returnTextViewPointer,
                        gtk_event_controller_get_current_event(returnControllerPointer),
                    ) != 0
                },
            )
        }
        view.addController(returnKeyController)
        applySettings(.default)
    }

    private static func refreshNoSpellTags(
        buffer: SourceBuffer,
        bufferPointer: UnsafeMutableRawPointer,
        tagPointer: UnsafeMutableRawPointer?,
    ) {
        guard let tagPointer else { return }
        let text = buffer.text
        // GtkTextBuffer offsets count code points.
        let totalLength = text.unicodeScalars.count
        guard totalLength > 0 else { return }
        swifty_notes_spelling_remove_no_spell_tag(
            bufferPointer,
            tagPointer,
            0,
            Int32(totalLength),
        )
        for range in MarkdownNoSpellRanges.ranges(in: text) {
            swifty_notes_spelling_apply_no_spell_tag(
                bufferPointer,
                tagPointer,
                Int32(range.lowerBound),
                Int32(range.upperBound),
            )
        }
    }

    /// Shows another text. `startingHistory` says that it is another document:
    /// undo must not reach into the previous one, even when both read the same.
    func setText(_ text: String, startingHistory: Bool = false) {
        // GtkTextBuffer refuses text holding a NUL and takes none of it; the
        // editor stayed empty, and the next keystroke saved that over the
        // note. A NUL shows (and is saved) as U+FFFD instead.
        let text = text.replacingNULs()
        if buffer.text != text || (startingHistory && (buffer.canUndo || buffer.canRedo)) {
            // This clears the undo history.
            buffer.text = text
            buffer.modified = false
            // Replacing the buffer text wholesale doesn't trigger
            // libspelling's incremental scanner — invalidate so the new
            // content actually gets checked.
            spellChecking?.invalidateAll()
        }
    }

    /// Changes the text as one step the user can undo, touching only the part
    /// that differs. Assigning `buffer.text` would clear the undo history.
    func replaceTextUndoably(_ text: String) {
        let old = Array(buffer.text.unicodeScalars)
        let new = Array(text.replacingNULs().unicodeScalars)
        let shorter = min(old.count, new.count)
        var prefix = 0
        while prefix < shorter, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < shorter - prefix, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        let removed = prefix ..< old.count - suffix
        let inserted = String(String.UnicodeScalarView(new[prefix ..< new.count - suffix]))
        guard !removed.isEmpty || !inserted.isEmpty else { return }
        buffer.beginUserAction()
        if !removed.isEmpty {
            buffer.delete(range: removed)
        }
        if !inserted.isEmpty {
            buffer.insert(inserted, at: prefix)
        }
        buffer.endUserAction()
    }

    func focus() {
        _ = view.grabFocus()
    }

    mutating func applySettings(_ settings: AppSettings) {
        view.wrapMode = settings.wrapsEditorLines ? .wordChar : .none
        view.tabWidth = settings.editorTabWidth
        view.insertSpacesInsteadOfTabs = settings.editorIndentStyle == .spaces
        currentFontSize = settings.editorFontSize
        fontStyle.setSize(currentFontSize)
        if let spellChecking {
            spellChecking.isEnabled = settings.spellCheckEnabled
            // Only push an explicit language when the user has chosen one,
            // and never nil: that drops the dictionary entirely on some
            // setups. The checker keeps what it was given last, so the way
            // back to the system locale is to name its language.
            if let language = settings.spellCheckLanguage {
                spellChecking.language = language
                hasChosenLanguage = true
            } else if hasChosenLanguage, let language = SpellChecking.systemLanguage {
                spellChecking.language = language
                hasChosenLanguage = false
            }
        }
    }

    func applyAutomaticStyleScheme(styleManager: StyleManager = .default) {
        buffer.styleScheme = SourceStyleSchemeManager.default.preferredScheme(dark: styleManager.dark)
    }
}

/// The font size of one editor, as a rule on the display for as long as the
/// editor lives.
@MainActor
private final class EditorFontStyle {
    let cssClass = "markdown-editor-font-\(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: ""))"
    private let provider = CSSProvider()

    init() {
        provider.addToDefaultDisplay()
    }

    isolated deinit {
        provider.removeFromDefaultDisplay()
    }

    func setSize(_ points: Int) {
        provider.loadFromString(".\(cssClass) { font-size: \(points)pt; }")
    }
}
