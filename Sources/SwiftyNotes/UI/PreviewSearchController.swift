import Adwaita
import Foundation

/// Drives a ``FindReplaceBar`` against the rendered ``MarkdownPreview``.
/// Mirrors the editor-side controller's contract — same engine,
/// same step semantics — minus the replace half (replacing inside
/// a rendered view doesn't make sense; the bar is mounted in
/// read-only mode).
@MainActor
final class PreviewSearchController {
    let bar: FindReplaceBar
    private let preview: MarkdownPreview

    private var lastQuery: String = ""
    private var lastOptions: SearchOptions = .init()

    /// Cached matches in document order. Refreshed whenever the
    /// bar's query / options change, or the preview re-renders
    /// (handled by the host window calling ``onPreviewRerendered()``
    /// after a render).
    private var matches: [PreviewMatch] = []
    private var activeIndex: Int?

    init(bar: FindReplaceBar, preview: MarkdownPreview) {
        self.bar = bar
        self.preview = preview
        // The preview bar is mounted read-only so the replace half
        // is locked off — replacing inside a rendered view isn't
        // meaningful.
        bar.isReadOnly = true
        wireBarCallbacks()
    }

    /// Host window calls this after every preview re-render so the
    /// match cache stays in sync with the visible content (otherwise
    /// active-match scrolling could land on a stale block index).
    func onPreviewRerendered() {
        guard !lastQuery.isEmpty else { return }
        let previousIndex = activeIndex
        recomputeMatches()
        if !matches.isEmpty {
            // An edit keeps the reader where they are: stepping to the first
            // match would scroll the preview away on every keystroke.
            activeIndex = min(previousIndex ?? 0, matches.count - 1)
            updateBarCount()
            preview.applySearchHighlights(matches: matches, activeIndex: activeIndex)
        } else {
            activeIndex = nil
            updateBarCount()
            // The previous query's highlights are gone (the render
            // wiped them) — keep state consistent so the next
            // typed character or close doesn't try to clear
            // already-cleared labels.
            preview.clearSearchHighlights()
        }
    }

    /// The preview shows another note: start over at its first match.
    func onPreviewOpenedAnotherNote() {
        guard !lastQuery.isEmpty else { return }
        applyQuery(lastQuery, options: lastOptions)
    }

    private func wireBarCallbacks() {
        bar.onQueryChanged = { [weak self] query, options in
            self?.applyQuery(query, options: options)
        }
        bar.onStepNext = { [weak self] in self?.step(forward: true) }
        bar.onStepPrev = { [weak self] in self?.step(forward: false) }
        bar.onClose = { [weak self] in self?.clearState() }
    }

    private func applyQuery(_ query: String, options: SearchOptions) {
        lastQuery = query
        lastOptions = options
        if query.isEmpty {
            clearState()
            return
        }
        recomputeMatches()
        activeIndex = nil
        if matches.isEmpty {
            updateBarCount()
            // No hits — drop any overlay attributes left over
            // from the previous query so the preview reads as
            // unhighlighted.
            preview.clearSearchHighlights()
        } else {
            step(forward: true)
        }
    }

    private func recomputeMatches() {
        matches = MarkdownSearchEngine.search(
            blocks: preview.debugLastRenderedBlocks,
            query: lastQuery,
            options: lastOptions,
        )
        if let active = activeIndex, active >= matches.count {
            activeIndex = matches.isEmpty ? nil : matches.count - 1
        }
    }

    private func step(forward: Bool) {
        guard !matches.isEmpty else {
            updateBarCount()
            return
        }
        let newIndex: Int
        if let active = activeIndex {
            if forward {
                newIndex = (active + 1) % matches.count
            } else {
                newIndex = (active - 1 + matches.count) % matches.count
            }
        } else {
            // First step after a query change: from the top of the
            // document. (Unlike the editor we don't have a "cursor"
            // to anchor against — the preview is a rendered view.)
            newIndex = forward ? 0 : matches.count - 1
        }
        activeIndex = newIndex
        preview.scrollToMatch(matches[newIndex])
        updateBarCount()
        // Each step refreshes the overlay so the new active-match
        // styling (saturated orange + bold) follows the cursor
        // across labels and code blocks.
        preview.applySearchHighlights(matches: matches, activeIndex: activeIndex)
    }

    private func updateBarCount() {
        if lastQuery.isEmpty {
            bar.setMatchCount(total: 0, activeDisplayIndex: nil)
            return
        }
        let total = matches.count
        let display: Int?
        if let activeIndex, total > 0 {
            display = activeIndex + 1
        } else {
            display = nil
        }
        bar.setMatchCount(total: total, activeDisplayIndex: display)
    }

    private func clearState() {
        lastQuery = ""
        matches.removeAll()
        activeIndex = nil
        bar.setMatchCount(total: 0, activeDisplayIndex: nil)
        preview.clearSearchHighlights()
    }
}

#if DEBUG
extension PreviewSearchController {
    var debugMatchCount: Int { matches.count }
    var debugActiveIndex: Int? { activeIndex }
    var debugCachedQuery: String { lastQuery }
}
#endif
