#if !os(macOS)
import Adwaita
import Foundation
@testable import SwiftyNotes
import Testing

struct EditorSearchControllerTests {
    @MainActor
    private static func makeRig(suffix: String, text: String) throws -> (
        editor: MarkdownEditor,
        bar: FindReplaceBar,
        controller: EditorSearchController,
    ) {
        let app = Application(id: "me.spaceinbox.swiftynotes.tests.editorsearch.\(suffix)")
        try app.register()
        let editor = MarkdownEditor()
        editor.setText(text)
        let bar = FindReplaceBar()
        let controller = EditorSearchController(bar: bar, view: editor.view, buffer: editor.buffer)
        return (editor, bar, controller)
    }

    @Test("Typing a query selects the first match at or after the cursor") @MainActor
    func typingAQuerySelectsTheFirstMatchAtOrAfterTheCursor() throws {
        let rig = try Self.makeRig(suffix: "firstmatch", text: "alpha beta alpha gamma alpha")
        // Cursor at start; first match is "alpha" at 0..<5.
        rig.editor.buffer.placeCursor(at: 0)
        rig.bar.debugTypeQuery("alpha")
        #expect(rig.editor.buffer.selectedRange == 0..<5)
        #expect(rig.controller.debugMatchCount == 3)
        #expect(rig.controller.debugActiveIndex == 0)
        #expect(rig.bar.countLabel.text == "1 of 3")
    }

    @Test("Next button steps forward and wraps from last to first") @MainActor
    func nextButtonStepsForwardAndWrapsFromLastToFirst() throws {
        let rig = try Self.makeRig(suffix: "next-wrap", text: "alpha beta alpha gamma alpha")
        rig.editor.buffer.placeCursor(at: 0)
        rig.bar.debugTypeQuery("alpha")
        rig.bar.debugClickNext()
        // Match 1 → match 2 (11..<16).
        #expect(rig.editor.buffer.selectedRange == 11..<16)
        #expect(rig.controller.debugActiveIndex == 1)

        rig.bar.debugClickNext()
        #expect(rig.editor.buffer.selectedRange == 23..<28)
        #expect(rig.controller.debugActiveIndex == 2)

        rig.bar.debugClickNext()
        // Wrap to first match.
        #expect(rig.editor.buffer.selectedRange == 0..<5)
        #expect(rig.controller.debugActiveIndex == 0)
    }

    @Test("Prev button steps backward and wraps from first to last") @MainActor
    func prevButtonStepsBackwardAndWrapsFromFirstToLast() throws {
        let rig = try Self.makeRig(suffix: "prev-wrap", text: "alpha beta alpha gamma alpha")
        rig.editor.buffer.placeCursor(at: 0)
        rig.bar.debugTypeQuery("alpha")
        // After first match it's at index 0. Prev should wrap to last.
        rig.bar.debugClickPrev()
        #expect(rig.controller.debugActiveIndex == 2)
        #expect(rig.editor.buffer.selectedRange == 23..<28)
    }

    @Test("Auto-step lands on the match nearest below the cursor, not always the first one") @MainActor
    func autoStepLandsOnTheMatchNearestBelowTheCursorNotAlways() throws {
        let rig = try Self.makeRig(suffix: "cursoraware", text: "alpha beta alpha gamma alpha")
        // Place cursor between match #1 and match #2.
        rig.editor.buffer.placeCursor(at: 7)
        rig.bar.debugTypeQuery("alpha")
        // The next match at or after offset 7 is match #2 (11..<16).
        #expect(rig.controller.debugActiveIndex == 1)
        #expect(rig.editor.buffer.selectedRange == 11..<16)
    }

    @Test("Toggling case-sensitive re-runs the search and updates the count") @MainActor
    func togglingCaseSensitiveReRunsTheSearchAndUpdatesTheCount() throws {
        let rig = try Self.makeRig(suffix: "case-toggle", text: "Test the testing testTube")
        rig.editor.buffer.placeCursor(at: 0)
        rig.bar.debugTypeQuery("test")
        // Case-insensitive default: 3 matches (Test, testing, testTube).
        #expect(rig.controller.debugMatchCount == 3)

        rig.bar.debugToggleCaseSensitive()
        // Only the lowercase "testing" and "testTube" contain "test"
        // with exact case (the "Test" at offset 0 drops out).
        #expect(rig.controller.debugMatchCount == 2)
    }

    @Test("Clearing the query clears matches + count") @MainActor
    func clearingTheQueryClearsMatchesCount() throws {
        let rig = try Self.makeRig(suffix: "clear", text: "alpha beta alpha")
        rig.bar.debugTypeQuery("alpha")
        #expect(rig.controller.debugMatchCount == 2)
        rig.bar.debugTypeQuery("")
        #expect(rig.controller.debugMatchCount == 0)
        #expect(rig.controller.debugActiveIndex == nil)
        #expect(rig.bar.countLabel.text.isEmpty)
    }

    @Test("Closing the bar resets state so a re-open starts fresh") @MainActor
    func closingTheBarResetsStateSoAReOpenStartsFresh() throws {
        let rig = try Self.makeRig(suffix: "close-reset", text: "alpha alpha")
        rig.bar.setVisible(true)
        rig.bar.debugTypeQuery("alpha")
        #expect(rig.controller.debugMatchCount == 2)
        rig.bar.setVisible(false)
        // onClose path cleared the cached query, so the cached
        // match list is empty even though the buffer still has
        // matches in it.
        #expect(rig.controller.debugMatchCount == 0)
        #expect(rig.controller.debugCachedQuery.isEmpty)
    }

    @Test("Editing the buffer re-scans cached matches") @MainActor
    func editingTheBufferReScansCachedMatches() throws {
        let rig = try Self.makeRig(suffix: "rescan", text: "foo foo foo")
        rig.editor.buffer.placeCursor(at: 0)
        rig.bar.debugTypeQuery("foo")
        #expect(rig.controller.debugMatchCount == 3)
        // Replace the buffer wholesale — the buffer-change handler
        // should pick this up and recompute.
        rig.editor.buffer.text = "foo bar baz qux foo"
        rig.controller.debugRecomputeFromBuffer()
        // Two matches left.
        #expect(rig.controller.debugMatchCount == 2)
    }

    @Test("Replace one swaps the active match and steps to the next") @MainActor
    func replaceOneSwapsTheActiveMatchAndStepsToTheNext() throws {
        let rig = try Self.makeRig(suffix: "replaceone", text: "foo bar foo baz foo")
        rig.bar.setVisible(true, mode: .replace)
        rig.bar.debugTypeQuery("foo")
        rig.bar.replacement = "X"
        // First match (offset 0..<3) is active. Replace.
        rig.bar.debugClickReplace()
        #expect(rig.editor.buffer.text == "X bar foo baz foo")
        // After replace, controller auto-steps to the next match
        // (which used to be at offset 8 and is now at offset 6).
        #expect(rig.editor.buffer.selectedRange == 6..<9)
        #expect(rig.controller.debugMatchCount == 2)
    }

    @Test("Replace all swaps every match and reports the count") @MainActor
    func replaceAllSwapsEveryMatchAndReportsTheCount() throws {
        let rig = try Self.makeRig(suffix: "replaceall", text: "foo bar foo baz foo")
        rig.bar.setVisible(true, mode: .replace)
        var observed: Int?
        rig.controller.onReplaceAllCompleted = { observed = $0 }
        rig.bar.debugTypeQuery("foo")
        rig.bar.replacement = "X"
        rig.bar.debugClickReplaceAll()
        #expect(rig.editor.buffer.text == "X bar X baz X")
        #expect(observed == 3)
        // After mass replace, matches against the new buffer are 0.
        #expect(rig.controller.debugMatchCount == 0)
    }

    @Test("Replace in regex mode expands backrefs") @MainActor
    func replaceInRegexModeExpandsBackrefs() throws {
        let rig = try Self.makeRig(suffix: "regexreplace", text: "hello world hello")
        rig.bar.setVisible(true, mode: .replace)
        rig.bar.options = SearchOptions(regex: true)
        rig.bar.debugTypeQuery("(h)ello")
        rig.bar.replacement = "[$1]ELLO"
        rig.bar.debugClickReplaceAll()
        #expect(rig.editor.buffer.text == "[h]ELLO world [h]ELLO")
    }

    @Test("Replace in read-only bar is a no-op") @MainActor
    func replaceInReadOnlyBarIsANoOp() throws {
        let rig = try Self.makeRig(suffix: "readonly-replace", text: "foo foo")
        rig.bar.isReadOnly = true
        rig.bar.setVisible(true, mode: .replace)
        rig.bar.debugTypeQuery("foo")
        rig.bar.replacement = "X"
        let before = rig.editor.buffer.text
        rig.bar.debugClickReplace()
        rig.bar.debugClickReplaceAll()
        #expect(rig.editor.buffer.text == before)
    }

    @Test("Replace with no active match is a no-op") @MainActor
    func replaceWithNoActiveMatchIsANoOp() throws {
        let rig = try Self.makeRig(suffix: "noactive-replace", text: "alpha beta")
        rig.bar.setVisible(true, mode: .replace)
        // Don't type anything — nothing active.
        let before = rig.editor.buffer.text
        rig.bar.replacement = "X"
        rig.bar.debugClickReplace()
        rig.bar.debugClickReplaceAll()
        #expect(rig.editor.buffer.text == before)
    }

    @Test("Highlight tags are created on first non-empty query") @MainActor
    func highlightTagsAreCreatedOnFirstNonEmptyQuery() throws {
        let rig = try Self.makeRig(suffix: "tag-created", text: "needle in a haystack with needle")
        // No tags exist before searching.
        #expect(rig.controller.debugMatchTagCreated == false)
        #expect(rig.controller.debugActiveTagCreated == false)
        rig.bar.debugTypeQuery("needle")
        // Both tags exist after the first match recomputation.
        #expect(rig.controller.debugMatchTagCreated == true)
        #expect(rig.controller.debugActiveTagCreated == true)
    }

    @Test("Clearing the bar removes match highlights from the buffer") @MainActor
    func clearingTheBarRemovesMatchHighlightsFromTheBuffer() throws {
        // We can't easily introspect which characters carry the tag
        // in a headless test, but the contract is: after close,
        // clear is called. Cover the path by ensuring the bar
        // transitions through close + the controller releases its
        // cached query.
        let rig = try Self.makeRig(suffix: "highlight-clear", text: "alpha alpha alpha")
        rig.bar.setVisible(true)
        rig.bar.debugTypeQuery("alpha")
        #expect(rig.controller.debugMatchCount == 3)
        rig.bar.setVisible(false)
        #expect(rig.controller.debugMatchCount == 0)
        #expect(rig.controller.debugActiveIndex == nil)
    }

    @Test("No matches → shows \"No matches\" + cursor doesn't move") @MainActor
    func noMatchesShowsNoMatchesCursorDoesntMove() throws {
        let rig = try Self.makeRig(suffix: "nomatches", text: "alpha beta gamma")
        rig.editor.buffer.placeCursor(at: 7)
        let cursorBefore = rig.editor.buffer.selectedRange
        rig.bar.debugTypeQuery("zzz")
        #expect(rig.controller.debugMatchCount == 0)
        #expect(rig.controller.debugActiveIndex == nil)
        #expect(rig.editor.buffer.selectedRange == cursorBefore)
        // Phase 7 polish: when the query is non-empty but produces
        // zero hits, the count label flips to "No matches" rather
        // than going invisible — gives users feedback that the
        // search actually ran.
        #expect(rig.bar.countLabel.text == "No matches")
        #expect(rig.bar.countLabel.visible == true)
    }

    // GtkTextBuffer offsets count Unicode scalars, Swift's String
    // distances count Characters. The texts below put a multi-scalar
    // Character (skin-tone emoji, flag, combining accent) before the
    // matches so the two units disagree.

    @Test("Selecting a match after a skin-tone emoji selects the match itself") @MainActor
    func selectingAMatchAfterASkinToneEmojiSelectsTheMatchItself() throws {
        let rig = try Self.makeRig(suffix: "emoji-select", text: "👍🏽 cat cat")
        rig.editor.buffer.placeCursor(at: 0)
        rig.bar.debugTypeQuery("cat")
        #expect(rig.controller.debugActiveIndex == 0)
        // 👍🏽 is two scalars, so the first "cat" starts at offset 3.
        #expect(rig.editor.buffer.selectedRange == 3..<6)
        #expect(Self.selectedText(of: rig.editor.buffer) == "cat")
    }

    @Test("Highlights after a flag emoji cover exactly the matches") @MainActor
    func highlightsAfterAFlagEmojiCoverExactlyTheMatches() throws {
        let rig = try Self.makeRig(suffix: "emoji-highlight", text: "🇷🇺 abc abc")
        rig.editor.buffer.placeCursor(at: 0)
        rig.bar.debugTypeQuery("abc")
        #expect(rig.editor.buffer.debugRuns(taggedWith: "swifty-notes-search-match-active") == ["abc"])
        #expect(rig.editor.buffer.debugRuns(taggedWith: "swifty-notes-search-match") == ["abc"])
    }

    @Test("Replace after a flag emoji replaces only the match") @MainActor
    func replaceAfterAFlagEmojiReplacesOnlyTheMatch() throws {
        let rig = try Self.makeRig(suffix: "emoji-replaceone", text: "🇷🇺 abc abc")
        rig.bar.setVisible(true, mode: .replace)
        rig.editor.buffer.placeCursor(at: 0)
        rig.bar.debugTypeQuery("abc")
        rig.bar.replacement = "X"
        rig.bar.debugClickReplace()
        #expect(rig.editor.buffer.text == "🇷🇺 X abc")
        // Steps on to the remaining "abc": 🇷🇺 (2) + " X " (3) = 5.
        #expect(rig.editor.buffer.selectedRange == 5..<8)
        #expect(Self.selectedText(of: rig.editor.buffer) == "abc")
    }

    @Test("Replace directly after a skin-tone emoji keeps the emoji whole") @MainActor
    func replaceDirectlyAfterASkinToneEmojiKeepsTheEmojiWhole() throws {
        let rig = try Self.makeRig(suffix: "emoji-adjacent", text: "👍🏽cat")
        rig.bar.setVisible(true, mode: .replace)
        rig.editor.buffer.placeCursor(at: 0)
        rig.bar.debugTypeQuery("cat")
        rig.bar.replacement = "dog"
        rig.bar.debugClickReplace()
        #expect(Array(rig.editor.buffer.text.unicodeScalars) == Array("👍🏽dog".unicodeScalars))
    }

    @Test("Replace all after a combining accent keeps the text intact") @MainActor
    func replaceAllAfterACombiningAccentKeepsTheTextIntact() throws {
        let rig = try Self.makeRig(suffix: "combining-replaceall", text: "e\u{301} x x")
        rig.bar.setVisible(true, mode: .replace)
        var observed: Int?
        rig.controller.onReplaceAllCompleted = { observed = $0 }
        rig.bar.debugTypeQuery("x")
        rig.bar.replacement = "YY"
        rig.bar.debugClickReplaceAll()
        #expect(Array(rig.editor.buffer.text.unicodeScalars) == Array("e\u{301} YY YY".unicodeScalars))
        #expect(observed == 2)
    }

    @Test("Auto-step reads the cursor offset in scalars after flag emoji") @MainActor
    func autoStepReadsTheCursorOffsetInScalarsAfterFlagEmoji() throws {
        let rig = try Self.makeRig(suffix: "emoji-cursor", text: "🇷🇺🇷🇺 cat x cat")
        // Scalar offset 5 is right before the first "cat" (two flags
        // of two scalars each, then a space).
        rig.editor.buffer.placeCursor(at: 5)
        rig.bar.debugTypeQuery("cat")
        #expect(rig.controller.debugActiveIndex == 0)
        #expect(rig.editor.buffer.selectedRange == 5..<8)
    }

    @MainActor
    private static func selectedText(of buffer: SourceBuffer) -> String? {
        FindReplaceCoordinator.substring(of: buffer.text, scalarOffsets: buffer.selectedRange)
    }

    @Test("Replace in regex mode fills in groups next to a lookaround (#108)", arguments: [
        ("name: Ann", #"(\w+)(?=:)"#, "**$1**", "**name**: Ann"),
        ("ä id=7", #"(?<=(\w)=)(\d)"#, "$1$2", "ä id=d7"),
    ]) @MainActor
    func replaceExpandsGroupsNextToLookaround(text: String, pattern: String, template: String, expected: String) throws {
        for all in [false, true] {
            let rig = try Self.makeRig(suffix: "lookaround\(template.count)\(all)", text: text)
            rig.bar.regexToggle.active = true
            rig.bar.debugTypeQuery(pattern)
            rig.bar.replaceEntry.text = template
            if all { rig.bar.debugClickReplaceAll() } else { rig.bar.debugClickReplace() }
            #expect(rig.editor.buffer.text == expected)
        }
    }

    @Test("Replace changes the match that was active, wherever an edit moved it (#112)") @MainActor
    func replaceFollowsTheActiveMatch() throws {
        let rig = try Self.makeRig(suffix: "follow", text: "aa x aa x aa")
        rig.editor.buffer.placeCursor(at: 0)
        rig.bar.debugTypeQuery("aa")
        rig.bar.debugClickNext()
        rig.editor.buffer.insert("aa ", at: 0)
        rig.bar.replaceEntry.text = "B"
        rig.bar.debugClickReplace()
        #expect(rig.editor.buffer.text == "aa aa x B x aa")
    }

    @Test("Replace All makes one edit, whatever the number of matches (#113)") @MainActor
    func replaceAllIsOneEdit() throws {
        let line = "ä word and 😀 word\n"
        let rig = try Self.makeRig(suffix: "bulk", text: String(repeating: line, count: 1000))
        rig.bar.debugTypeQuery("word")
        rig.bar.replaceEntry.text = "longer"
        var changes = 0
        rig.editor.buffer.onChanged { changes += 1 }
        rig.bar.debugClickReplaceAll()
        #expect(changes <= 2)
        let expected = String(repeating: "ä longer and 😀 longer\n", count: 1000)
        #expect(rig.editor.buffer.text == expected)
        rig.editor.buffer.undo()
        #expect(rig.editor.buffer.text == String(repeating: line, count: 1000))
    }

    @Test("Closing an editor frees its buffer (#137)") @MainActor
    func editorBufferIsFreed() throws {
        let app = Application(id: "me.spaceinbox.swiftynotes.tests.editorsearch.freed")
        try app.register()
        weak var wrapper: SourceBuffer?
        do {
            let editor = MarkdownEditor()
            editor.setText("text")
            wrapper = editor.buffer
            #expect(wrapper != nil)
        }
        MainContext.pump(for: .milliseconds(50))
        #expect(wrapper == nil)
    }
}

extension SourceBuffer {
    /// The runs of buffer text that carry the GtkTextTag named
    /// `tagName`, in document order. Reads the buffer through GTK's
    /// own iterators, so the result is what the user sees painted.
    @MainActor
    func debugRuns(taggedWith tagName: String) -> [String] {
        let bufferPointer = UnsafeMutablePointer<GtkTextBuffer>(opaquePointer)
        guard let table = gtk_text_buffer_get_tag_table(bufferPointer),
              let tag = gtk_text_tag_table_lookup(table, tagName)
        else { return [] }
        var runs: [String] = []
        var current = String.UnicodeScalarView()
        let count = Int(gtk_text_buffer_get_char_count(bufferPointer))
        for offset in 0..<count {
            var iter = GtkTextIter()
            gtk_text_buffer_get_iter_at_offset(bufferPointer, &iter, Int32(offset))
            if gtk_text_iter_has_tag(&iter, tag) != 0,
               let scalar = Unicode.Scalar(gtk_text_iter_get_char(&iter))
            {
                current.append(scalar)
            } else if !current.isEmpty {
                runs.append(String(current))
                current = String.UnicodeScalarView()
            }
        }
        if !current.isEmpty {
            runs.append(String(current))
        }
        return runs
    }
}
#endif
