#if !os(macOS)
    import Adwaita
    import CAdwaita
    import Foundation
    @testable import SwiftyNotes
    import Testing

    @Suite(.serialized)
    struct CommandPaletteWindowTests {
        @MainActor
        private static func ensureAdwInit() {
            struct Once { nonisolated(unsafe) static var done = false }
            guard !Once.done else { return }
            adw_init()
            Once.done = true
        }

        @MainActor
        private static func makePalette(
            suffix: String,
            headings: [Heading],
            currentID: String? = nil,
            recents: [String] = [],
            onPick: @escaping (String) -> Void = { _ in },
            onClosed: @escaping () -> Void = {},
        ) throws -> CommandPaletteWindow {
            Self.ensureAdwInit()
            let app = Application(id: "me.spaceinbox.swiftynotes.tests.palette.\(suffix)")
            try app.register()
            let parent = ApplicationWindow(application: app)
            let palette = CommandPaletteWindow(
                transientFor: parent,
                headings: headings,
                currentID: currentID,
                recents: recents,
                onPick: onPick,
                onClosed: onClosed,
            )
            // Present it as the app does: picking a row or pressing Escape
            // closes the dialog, and closing one that was never presented
            // is an Adwaita-CRITICAL.
            palette.present()
            return palette
        }

        private static let sampleHeadings: [Heading] = [
            .init(id: "overview", level: 2, text: "Overview", blockIndex: 0, line: 1),
            .init(id: "goals", level: 3, text: "Goals", blockIndex: 1, line: 3),
            .init(id: "features", level: 2, text: "Features", blockIndex: 2, line: 5),
            .init(id: "outline", level: 3, text: "Markdown Outline", blockIndex: 3, line: 7),
            .init(id: "search", level: 3, text: "Search v2", blockIndex: 4, line: 9),
        ]

        @Test("Empty query shows recents first, then the rest in document order") @MainActor
        func emptyQueryShowsRecentsFirstThenTheRestInDocumentOrder() throws {
            let palette = try Self.makePalette(
                suffix: "recents",
                headings: Self.sampleHeadings,
                recents: ["search", "goals"],
            )
            // Recents lead (newest first), remaining headings follow in
            // document order excluding already-listed recents.
            #expect(palette.debugItems.map(\.id) == ["search", "goals", "overview", "features", "outline"])
        }

        @Test("Empty query falls back to document order when there are no recents") @MainActor
        func emptyQueryFallsBackToDocumentOrderWhenThereAreNoRecents() throws {
            let palette = try Self.makePalette(suffix: "norecents", headings: Self.sampleHeadings)
            #expect(palette.debugItems.map(\.id) == ["overview", "goals", "features", "outline", "search"])
        }

        @Test("Typing a query switches to ranked match list") @MainActor
        func typingAQuerySwitchesToRankedMatchList() throws {
            let palette = try Self.makePalette(suffix: "ranked", headings: Self.sampleHeadings)
            palette.debugSetQuery("outline")
            // Markdown Outline matches title-contains (rank 1); other rows
            // don't contain "outline" so they drop out.
            #expect(palette.debugItems.map(\.id) == ["outline"])
        }

        @Test("currentID defaults the highlight to that row when query is empty") @MainActor
        func currentIDDefaultsTheHighlightToThatRowWhenQueryIsEmpty() throws {
            let palette = try Self.makePalette(
                suffix: "current",
                headings: Self.sampleHeadings,
                currentID: "features",
            )
            // No recents → items come in document order; "features" is
            // index 2 in that ordering.
            #expect(palette.debugHighlightIndex == 2)
        }

        @Test("Arrow-down moves highlight forward, clamped at the end") @MainActor
        func arrowDownMovesHighlightForwardClampedAtTheEnd() throws {
            let palette = try Self.makePalette(suffix: "arrow", headings: Self.sampleHeadings)
            #expect(palette.debugHighlightIndex == 0)
            palette.debugMove(by: 1)
            #expect(palette.debugHighlightIndex == 1)
            palette.debugMove(by: 5) // beyond end
            #expect(palette.debugHighlightIndex == Self.sampleHeadings.count - 1)
            palette.debugMove(by: -100) // beyond start
            #expect(palette.debugHighlightIndex == 0)
        }

        @Test("Enter activates the highlighted row and calls onPick") @MainActor
        func enterActivatesTheHighlightedRowAndCallsOnPick() throws {
            @MainActor
            final class PickRecorder {
                var picked: String?
                var closes = 0
            }
            let recorder = PickRecorder()
            let palette = try Self.makePalette(
                suffix: "enter",
                headings: Self.sampleHeadings,
                onPick: { id in
                    recorder.picked = id
                },
                onClosed: { recorder.closes += 1 },
            )
            palette.debugMove(by: 2) // highlight Features
            palette.debugActivateHighlighted()
            #expect(recorder.picked == "features")
            #expect(recorder.closes == 1)
        }

        /// Regression guard: commit `2d19306` permanently moves focus to SearchEntry.
        /// `GtkSearchEntry` intercepts Escape by emitting `stop-search` + returning
        /// `GDK_EVENT_STOP`, so the `GTK_SHORTCUT_SCOPE_LOCAL` shortcut on the dialog
        /// never fires.  The fix is to connect `onStopSearch` — the GTK4-idiomatic
        /// signal SearchEntry emits precisely so parent containers can dismiss.
        ///
        /// This test emits `stop-search` directly (simulating what GTK does when
        /// the user presses Escape with focus on the search entry) and verifies that
        /// the palette closes.
        @Test("Escape via stop-search signal closes the palette") @MainActor
        func escapeViaStopSearchSignalClosesThePalette() throws {
            @MainActor
            final class CloseCounter {
                var count = 0
            }
            let closes = CloseCounter()
            let palette = try Self.makePalette(
                suffix: "esc-stop-search",
                headings: Self.sampleHeadings,
                onClosed: { closes.count += 1 },
            )
            // Simulate what GtkSearchEntry does when Escape is pressed.
            palette.debugEmitStopSearch()
            #expect(closes.count == 1)
        }
    }
#endif
