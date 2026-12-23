import Adwaita
import Foundation

// Shared navigation (scroll-to-heading, scroll-spy plumbing, reorder,
// folding, starter heading) comes from ``OutlineHosting``; this file
// keeps only what is specific to the standalone document window —
// plain visibility state (no persistence) and the palette without
// per-note recents hydration.
extension ExternalDocumentWindow: OutlineHosting, GlobalShortcutHost {}

extension ExternalDocumentWindow {
    func toggleOutlineVisibility() {
        isOutlineVisible = !isOutlineVisible
        applyOutlineVisibility()
    }

    func applyOutlineVisibility() {
        outlineSplitView.showSidebar = isOutlineVisible
        if isOutlineVisible {
            outlineToggleButton.addCSSClass(.activeCSSClass)
        } else {
            outlineToggleButton.removeCSSClass(.activeCSSClass)
        }
        outlineToggleButton.tooltipText = isOutlineVisible
            ? "Hide outline (F9)".localized
            : "Show outline (F9)".localized
    }

    func openCommandPalette() {
        // Ctrl+G again, or the button behind it, puts the palette away.
        if let activeCommandPalette {
            activeCommandPalette.close()
            return
        }
        guard !currentHeadings.isEmpty else {
            toastOverlay.addToast(Toast.plain("No headings to jump to.".localized))
            return
        }
        let palette = CommandPaletteWindow(
            transientFor: window,
            headings: currentHeadings,
            currentID: outlineSidebar.activeHeadingID,
            recents: outlineRecentJumps.ids,
            onPick: { [weak self] id in
                guard let self else { return }
                outlineRecentJumps.record(id)
                if let heading = currentHeadings.first(where: { $0.id == id }) {
                    scrollToHeading(heading)
                }
            },
            onClosed: { [weak self] in
                self?.activeCommandPalette = nil
            },
        )
        activeCommandPalette = palette
        palette.present()
    }

    /// Re-extracts the outline and pushes it into the sidebar. Unlike
    /// ``MainWindow``, there is no per-note persistence to hydrate —
    /// a standalone document window lives and dies with its file.
    func refreshOutline(markdown: String, blocks: [RenderedBlock]) {
        let headings = MarkdownOutlineExtractor.extract(markdown: markdown, blocks: blocks)
        outlineSidebar.setHeadings(headings)
        currentHeadings = headings
        applyEditorFolding()
    }
}

private extension String {
    static let activeCSSClass = "active"
}
