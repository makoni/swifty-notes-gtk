#if !os(macOS)
import Adwaita
import CAdwaita
import Foundation
@testable import SwiftyNotes
import Testing

struct FindReplaceBarWidgetTests {
    @MainActor
    private static func makeBar(suffix: String) throws -> FindReplaceBar {
        let app = Application(id: "me.spaceinbox.swiftynotes.tests.findreplace.\(suffix)")
        try app.register()
        return FindReplaceBar()
    }

    @Test("Bar starts hidden in find mode with no query") @MainActor
    func barStartsHiddenInFindModeWithNoQuery() throws {
        let bar = try Self.makeBar(suffix: "initial")
        #expect(bar.isVisible == false)
        #expect(bar.mode == .find)
        #expect(bar.query.isEmpty)
        #expect(bar.replacement.isEmpty)
        #expect(bar.options == SearchOptions())
    }

    @MainActor
    private static func frame(of widget: Widget, in ancestor: Widget) -> (x: Double, y: Double, width: Double, height: Double)? {
        var rect = graphene_rect_t()
        guard gtk_widget_compute_bounds(widget.widgetPointer, ancestor.widgetPointer, &rect) != 0 else { return nil }
        return (Double(rect.origin.x), Double(rect.origin.y), Double(rect.size.width), Double(rect.size.height))
    }

    @Test("Every control fits in the narrowest pane, with room to type", arguments: [PaneLayout.minimumEditorWidth, PaneLayout.minimumPreviewWidth, 900]) @MainActor
    func everyControlFits(width: Int) throws {
        let bar = try Self.makeBar(suffix: "fits\(width)")
        let window = Window()
        defer { window.destroy() }
        window.setDefaultSize(width: 1000, height: 400)
        let pane = Box(orientation: .vertical, spacing: 0)
        pane.hexpand = true
        let rest = Box(orientation: .vertical, spacing: 0)
        rest.setSizeRequest(width: 1000 - width, height: 300)
        let row = Box(orientation: .horizontal, spacing: 0)
        row.append(pane)
        row.append(rest)
        // What the pane holds below the bar must not decide its width.
        let content = ScrolledWindow(child: Label("text"))
        content.vexpand = true
        pane.append(bar.root)
        pane.append(content)
        window.content = row
        window.present()
        bar.setVisible(true, mode: .replace)
        bar.query = "query"
        bar.setMatchCount(total: 1200, activeDisplayIndex: 1100)
        // The bar slides open and picks its layout over several frames, which
        // take longer on a busy machine: wait until it is all there.
        func isLaidOut() -> Bool {
            guard pane.width == width,
                  let layout = gtk_label_get_layout(bar.countLabel.opaquePointer), pango_layout_is_ellipsized(layout) == 0,
                  let content = Self.frame(of: content, in: pane),
                  let entry = Self.frame(of: bar.findEntry, in: pane),
                  let next = Self.frame(of: bar.nextButton, in: pane),
                  let last = Self.frame(of: bar.replaceAllButton, in: pane)
            else { return false }
            return (next.y < entry.y + entry.height) == (width == 900) && last.y + last.height <= content.y
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while !isLaidOut(), clock.now < deadline {
            MainContext.pump(for: .milliseconds(20))
        }
        // And it stays so.
        MainContext.pump(for: .milliseconds(200))

        #expect(pane.width == width)
        #expect(bar.findEntry.width >= 150)
        #expect(bar.replaceEntry.width >= 150)
        #expect(!gtk_label_get_layout(bar.countLabel.opaquePointer).map { pango_layout_is_ellipsized($0) != 0 }!)
        let controls: [Widget] = [
            bar.findEntry, bar.caseSensitiveToggle, bar.wholeWordToggle, bar.regexToggle, bar.countLabel,
            bar.prevButton, bar.nextButton, bar.replaceEntry, bar.replaceButton, bar.replaceAllButton,
        ]
        let contentTop = try #require(Self.frame(of: content, in: pane)).y
        for control in controls {
            let bounds = try #require(Self.frame(of: control, in: pane))
            #expect(bounds.x >= 0 && bounds.x + bounds.width <= Double(width), "\(control.tooltipText ?? "")")
            #expect(bounds.y + bounds.height <= contentTop)
        }
        // Side by side where there is room.
        let entry = try #require(Self.frame(of: bar.findEntry, in: pane))
        let next = try #require(Self.frame(of: bar.nextButton, in: pane))
        #expect((next.y < entry.y + entry.height) == (width == 900))
    }

    @Test("setVisible true opens in the requested mode") @MainActor
    func setVisibleTrueOpensInTheRequestedMode() throws {
        let bar = try Self.makeBar(suffix: "open")
        bar.setVisible(true, mode: .find)
        #expect(bar.isVisible == true)
        #expect(bar.mode == .find)

        bar.setVisible(true, mode: .replace)
        #expect(bar.mode == .replace)
    }

    @Test("Typing in the find entry fires onQueryChanged with current options") @MainActor
    func typingInTheFindEntryFiresOnQueryChangedWithCurrentOptions() throws {
        let bar = try Self.makeBar(suffix: "querychanged")
        var observed: [(String, SearchOptions)] = []
        bar.onQueryChanged = { query, options in
            observed.append((query, options))
        }
        bar.debugTypeQuery("hello")
        #expect(observed.last?.0 == "hello")
        #expect(observed.last?.1 == SearchOptions())
    }

    @Test("Toggling case sensitivity flows through to options + re-fires query") @MainActor
    func togglingCaseSensitivityFlowsThroughToOptionsReFiresQuery() throws {
        let bar = try Self.makeBar(suffix: "casetoggle")
        bar.query = "term"
        var lastOptions: SearchOptions?
        bar.onQueryChanged = { _, options in
            lastOptions = options
        }
        bar.debugToggleCaseSensitive()
        #expect(bar.options.caseSensitive == true)
        #expect(lastOptions?.caseSensitive == true)
    }

    @Test("Next + prev buttons fire their callbacks") @MainActor
    func nextPrevButtonsFireTheirCallbacks() throws {
        let bar = try Self.makeBar(suffix: "step")
        var nextCount = 0
        var prevCount = 0
        bar.onStepNext = { nextCount += 1 }
        bar.onStepPrev = { prevCount += 1 }
        bar.debugClickNext()
        bar.debugClickPrev()
        #expect(nextCount == 1)
        #expect(prevCount == 1)
    }

    @Test("Replace + replace-all buttons fire their callbacks in replace mode") @MainActor
    func replaceReplaceAllButtonsFireTheirCallbacksInReplaceMode() throws {
        let bar = try Self.makeBar(suffix: "replace")
        bar.setVisible(true, mode: .replace)
        var replaceOne = 0
        var replaceAll = 0
        bar.onReplaceOne = { replaceOne += 1 }
        bar.onReplaceAll = { replaceAll += 1 }
        bar.debugClickReplace()
        bar.debugClickReplaceAll()
        #expect(replaceOne == 1)
        #expect(replaceAll == 1)
    }

    @Test("Read-only bar disables replace controls and never fires their callbacks") @MainActor
    func readOnlyBarDisablesReplaceControlsAndNeverFiresTheirCallbacks() throws {
        let bar = try Self.makeBar(suffix: "readonly")
        bar.isReadOnly = true
        bar.setVisible(true, mode: .replace)
        var replaceOne = 0
        bar.onReplaceOne = { replaceOne += 1 }
        bar.debugClickReplace()
        // Disabled buttons in GTK don't fire `clicked`, so the
        // callback should remain at zero.
        #expect(replaceOne == 0)
        #expect(bar.replaceButton.sensitive == false)
        #expect(bar.replaceAllButton.sensitive == false)
    }

    @Test("setMatchCount renders the standard \"N of M\" label") @MainActor
    func setMatchCountRendersTheStandardNOfMLabel() throws {
        let bar = try Self.makeBar(suffix: "count")
        bar.setMatchCount(total: 0, activeDisplayIndex: nil)
        // No query typed yet — empty state is silent.
        #expect(bar.countLabel.text.isEmpty)
        #expect(bar.countLabel.visible == false)

        bar.setMatchCount(total: 17, activeDisplayIndex: 3)
        #expect(bar.countLabel.text == "3 of 17")
        #expect(bar.countLabel.visible == true)

        // No active index — just total. Used when the controller has
        // counted matches but hasn't activated one yet.
        bar.setMatchCount(total: 5, activeDisplayIndex: nil)
        #expect(bar.countLabel.text == "5 matches")

        bar.setMatchCount(total: 1, activeDisplayIndex: nil)
        #expect(bar.countLabel.text == "1 match")

        // Empty-state feedback: when the query is non-empty but
        // produced zero matches, surface "No matches" instead of
        // leaving the label invisible.
        bar.query = "zzz"
        bar.setMatchCount(total: 0, activeDisplayIndex: nil)
        #expect(bar.countLabel.text == "No matches")
        #expect(bar.countLabel.visible == true)
    }

    @Test("Programmatic query setter does NOT fire onQueryChanged") @MainActor
    func programmaticQuerySetterDoesNOTFireOnQueryChanged() throws {
        let bar = try Self.makeBar(suffix: "programmatic")
        var fired = false
        bar.onQueryChanged = { _, _ in fired = true }
        bar.query = "programmed text"
        // Programmatic writes are intentionally silent so a
        // controller can pre-fill the field on Ctrl+F (e.g. with the
        // current selection) without immediately re-running search
        // on a phantom user-input event. `notifyQueryChanged()` is
        // the explicit opt-in.
        #expect(fired == false)
        bar.notifyQueryChanged()
        #expect(fired == true)
    }

    @Test("setVisible false fires onClose") @MainActor
    func setVisibleFalseFiresOnClose() throws {
        let bar = try Self.makeBar(suffix: "close")
        bar.setVisible(true)
        var closed = false
        bar.onClose = { closed = true }
        bar.setVisible(false)
        #expect(closed == true)
    }
}
#endif
