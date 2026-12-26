import Adwaita
import CAdwaita
import CSpelling
import Foundation
import MathEngine

@MainActor
final class MarkdownPreview {
    private enum ResolvedImageSource {
        case local(URL)
        case remote(URL)
    }

    private typealias ListPreviewItem = (text: RenderedText, depth: Int, marker: String, loose: Bool, taskIndex: Int?)

    /// Inline segment carried inside a ``PreviewRow/richTextRun``.
    ///
    /// A heading and the paragraphs that follow it coalesce into one
    /// rich-text Label rather than a widget apiece — the scroll cost of a
    /// long note is dominated by walking the widget tree, so collapsing
    /// runs of pure text is where the frame budget comes back. Segments
    /// describe what each part of that Label is, so the markup builder can
    /// apply the right Pango styling.
    enum RichTextSegment: Sendable, Equatable {
        case heading(level: Int, text: RenderedText)
        case paragraph(text: RenderedText)

        var equalityKey: String {
            switch self {
            case let .heading(level, text):
                "h:\(level):\(text.plainText)"
            case let .paragraph(text):
                "p:\(text.plainText)"
            }
        }
    }

    private enum PreviewRow: Equatable {
        case heading(level: Int, text: RenderedText)
        case paragraphRun([RenderedText])
        case richTextRun([RichTextSegment])
        case codeBlock(code: String, language: String?)
        case blockquoteRun([RenderedText])
        case list(items: [ListPreviewItem])
        case thematicBreak
        case table(headers: [RenderedText], rows: [[RenderedText]], alignments: [RenderedTableAlignment])
        case image(alt: String, source: String?, title: String?, style: ImageBlockStyle)
        case imageGroup(items: [RenderedImageItem], style: ImageBlockStyle)
        /// A display formula on its own line.
        case math(tex: String)

        /// The row's inline formulas, in the order their U+FFFC markers
        /// appear in the row's labels.
        var mathSpans: [MathSpan] {
            switch self {
            case let .heading(_, text):
                text.mathSpans
            case let .paragraphRun(texts), let .blockquoteRun(texts):
                texts.flatMap(\.mathSpans)
            case let .richTextRun(segments):
                segments.flatMap { segment -> [MathSpan] in
                    switch segment {
                    case let .heading(_, text), let .paragraph(text):
                        text.mathSpans
                    }
                }
            case let .list(items):
                items.flatMap(\.text.mathSpans)
            case let .math(tex):
                [MathSpan(tex: tex, isDisplay: true)]
            case .codeBlock, .thematicBreak, .table, .image, .imageGroup:
                []
            }
        }

        var supportsVirtualization: Bool {
            switch self {
            case .image, .imageGroup:
                false
            default:
                true
            }
        }

        var supportsIncrementalUpdate: Bool {
            switch self {
            case .image, .imageGroup:
                false
            default:
                true
            }
        }

        var supportsCustomTextLayout: Bool {
            switch self {
            case .heading, .paragraphRun, .richTextRun, .blockquoteRun, .thematicBreak:
                true
            case let .list(items):
                items.allSatisfy { $0.taskIndex == nil }
            case .codeBlock, .table, .image, .imageGroup, .math:
                false
            }
        }

        static func == (lhs: PreviewRow, rhs: PreviewRow) -> Bool {
            switch (lhs, rhs) {
            case let (.heading(lhsLevel, lhsText), .heading(rhsLevel, rhsText)):
                lhsLevel == rhsLevel && lhsText == rhsText
            case let (.paragraphRun(lhsTexts), .paragraphRun(rhsTexts)):
                lhsTexts == rhsTexts
            case let (.richTextRun(lhsSegs), .richTextRun(rhsSegs)):
                lhsSegs == rhsSegs
            case let (.codeBlock(lhsCode, lhsLanguage), .codeBlock(rhsCode, rhsLanguage)):
                lhsCode == rhsCode && lhsLanguage == rhsLanguage
            case let (.blockquoteRun(lhsTexts), .blockquoteRun(rhsTexts)):
                lhsTexts == rhsTexts
            case let (.list(lhsItems), .list(rhsItems)):
                lhsItems.elementsEqual(rhsItems) { lhsItem, rhsItem in
                    lhsItem.text == rhsItem.text
                        && lhsItem.depth == rhsItem.depth
                        && lhsItem.marker == rhsItem.marker
                        && lhsItem.loose == rhsItem.loose
                        && lhsItem.taskIndex == rhsItem.taskIndex
                }
            case (.thematicBreak, .thematicBreak):
                true
            case let (.table(lhsHeaders, lhsRows, lhsAlignments), .table(rhsHeaders, rhsRows, rhsAlignments)):
                lhsHeaders == rhsHeaders && lhsRows == rhsRows && lhsAlignments == rhsAlignments
            case let (.image(lhsAlt, lhsSource, lhsTitle, lhsStyle), .image(rhsAlt, rhsSource, rhsTitle, rhsStyle)):
                lhsAlt == rhsAlt && lhsSource == rhsSource && lhsTitle == rhsTitle && lhsStyle == rhsStyle
            case let (.imageGroup(lhsItems, lhsStyle), .imageGroup(rhsItems, rhsStyle)):
                lhsItems == rhsItems && lhsStyle == rhsStyle
            case let (.math(lhsTeX), .math(rhsTeX)):
                lhsTeX == rhsTeX
            default:
                false
            }
        }
    }

    private enum RenderMode: Equatable {
        case stacked
        case virtualized
        case customText
    }

    private struct RowDiff {
        let prefixCount: Int
        let oldChangedRange: Range<Int>
        let newChangedRange: Range<Int>

        var hasChanges: Bool {
            !oldChangedRange.isEmpty || !newChangedRange.isEmpty
        }

        static func between(old oldRows: [PreviewRow], new newRows: [PreviewRow]) -> Self {
            let sharedCount = min(oldRows.count, newRows.count)
            var prefixCount = 0
            while prefixCount < sharedCount, oldRows[prefixCount] == newRows[prefixCount] {
                prefixCount += 1
            }

            var suffixCount = 0
            while suffixCount < sharedCount - prefixCount,
                  oldRows[oldRows.count - 1 - suffixCount] == newRows[newRows.count - 1 - suffixCount]
            {
                suffixCount += 1
            }

            return .init(
                prefixCount: prefixCount,
                oldChangedRange: prefixCount ..< (oldRows.count - suffixCount),
                newChangedRange: prefixCount ..< (newRows.count - suffixCount),
            )
        }
    }

    let container: Box
    let rootScroll: ScrolledWindow

    private enum PreviewMetrics {
        static let listIndentPerLevel = 10
        static let listMarkerSpacing = 4
        static let badgeImageHeight = 22
        static let badgeSpacing = 6
        static let badgeLineSpacing = 4
    }

    /// Every text label of the preview carries it; see the rule in
    /// ``previewCSS``.
    static let repaintBoxCSSClass = "preview-repaint-box"

    private static let previewCSS = CSSProvider.loadGlobal("""
    .preview-list-row {
        margin-top: 1px;
        margin-bottom: 1px;
        padding-top: 0;
        padding-bottom: 0;
        min-height: 0;
    }

    .preview-compact-list-row {
        margin-top: 2px;
        margin-bottom: 2px;
    }

    .preview-task-list-row {
        margin-top: 2px;
        margin-bottom: 2px;
    }

    /* Prose line-heights (paragraph, blockquote, compact and task list
       labels/markers) live in the static PreviewTypography stylesheet
       (PreviewTypography.installGlobalStylesheet) — each preview selects
       its line-spacing step with a preview-spacing-* class — so they
       must not be pinned here either. */

    .preview-nested-list-row {
        margin-top: 2px;
        margin-bottom: 2px;
    }

    /* A list item the author put behind a blank line in the source
       gets paragraph-style top margin — only the items that were
       blank-separated push apart, contiguous tight runs stay
       together. The gap matches the container's 20px inter-block
       spacing so a blank-separated item visually reads as the start
       of a fresh sub-list, identical to having two distinct lists. */
    .preview-loose-list-row {
        margin-top: 18px;
    }

    .preview-compact-list-label,
    .preview-compact-list-marker,
    .preview-task-list-label,
    .preview-task-list-marker {
        margin-top: 0;
        margin-bottom: 0;
        padding-top: 0;
        padding-bottom: 0;
        min-height: 0;
    }

    .preview-image-link {
        padding: 0;
        margin: 0;
        min-width: 0;
        min-height: 0;
        background: transparent;
    }

    .preview-image-link:hover {
        opacity: 0.85;
    }

    .preview-image-group {
        padding: 0;
        margin: 0;
        min-width: 0;
        min-height: 0;
        background: transparent;
    }

    .preview-image-card {
        padding: 14px;
    }

    /* Let the card (`.preview-code-block`) own the background so the
       SWIFT-style language badge and the syntax-highlighted code share
       one visual surface. SourceBuffer's style-scheme would otherwise
       paint the code area in its own scheme background, producing a
       darker inset rectangle. We keep the scheme's token colours for
       highlighting but blank out every background layer. */
    .preview-code-sourceview,
    .preview-code-sourceview text,
    .preview-code-sourceview text selection {
        background: transparent;
        background-color: transparent;
    }

    .preview-code-scroll,
    .preview-table-scroll {
        background: transparent;
        background-color: transparent;
    }

    .preview-table-grid {
        padding: 0;
    }

    .preview-table-cell {
        padding: 8px 14px;
    }

    .preview-table-header {
        padding: 10px 14px;
        font-weight: 700;
        border-bottom: 2px solid alpha(@window_fg_color, 0.16);
        /* Tall enough for the copy button, so it stays off the first row. */
        min-height: 22px;
    }

    /* The copy button sits over the end of the header row. The whole column
       leaves it room, so its heading stays aligned with its cells. The
       grid's direction decides the side: a cell may have its own. */
    .preview-table-grid:dir(ltr) .preview-table-last-column {
        padding-right: 46px;
    }

    .preview-table-grid:dir(rtl) .preview-table-last-column {
        padding-left: 46px;
    }

    .preview-table-row-divider {
        border-bottom: 1px solid alpha(@window_fg_color, 0.08);
    }

    /* A background too faint to see (it changes no pixel by more than
       one level), so that GTK repaints a text widget's whole box when
       the widget moves. GTK sizes a text node by its glyphs' unhinted
       ink but draws them hinted, which can lift a glyph's top edge one
       pixel row above that size. When the text moves, as rows below a
       formula or code block do once those are laid out, GTK 4.24's GL
       and Vulkan renderers repaint only the old size and leave that
       row behind: stray dots beside the tops of letters like d and k.
       The fill makes the box part of what is repainted. */
    .preview-repaint-box,
    .preview-code-sourceview text {
        background-color: alpha(@window_bg_color, 0.004);
    }

    """)

    private var baseDirectory: URL?
    private weak var window: ApplicationWindow?
    private let remoteImageLoader: PreviewRemoteImageLoadHandler
    private var animatedImagePlayers: [PreviewAnimatedImagePlayer] = []
    /// Grows whenever the rows are thrown away. A download that finishes after
    /// that was for a picture nobody sees any more.
    private var rowsGeneration = 0
    private var lastObservedPreviewWidth: Int = -1
    private var lastRenderedBlocks: [RenderedBlock] = []
    private var renderedRows: [PreviewRow] = [] {
        didSet {
            rendersMath = renderedRows.contains { !$0.mathSpans.isEmpty }
        }
    }

    /// Whether the rendered rows have formulas.
    private var rendersMath = false
    /// Maps `RenderedBlock` index (the same one stored on
    /// ``Heading.blockIndex``) to the matching ``PreviewRow`` index
    /// in `container.children()`. Populated by ``makeRows`` so the
    /// outline scroll-spy can find each heading's rendered widget
    /// even when adjacent blocks were grouped into a single row
    /// (consecutive paragraphs collapse into one `paragraphRun`,
    /// list items collapse into one `list`, …).
    private(set) var headingBlockToRowIndex: [Int: Int] = [:]
    /// Same shape as ``headingBlockToRowIndex`` but covers EVERY
    /// block — paragraphs, lists, code, tables. Used by the
    /// preview-side search controller (#26) to scroll to the
    /// rendered widget for a given match's block.
    private(set) var blockToRowIndex: [Int: Int] = [:]

    /// Where each block's searchable plain text lives inside its
    /// rendered Label's plain text. Needed by the preview-side
    /// match-highlight overlay (#27) so a PangoAttrList for one
    /// match can be turned into the byte range it occupies inside
    /// the rendered Label, even when the row coalesces several
    /// blocks (`paragraphRun`, `richTextRun`, `blockquoteRun`,
    /// flat-list-as-label) or pads each item with a marker glyph.
    ///
    /// Blocks that don't fit the "single Pango Label" model are
    /// deliberately absent: tables (Label content joins cells in a
    /// different order than the engine's searchable view), task
    /// lists (Grid / Box layout, no single label), images / image
    /// groups / thematic breaks (engine doesn't search them). The
    /// highlight pass simply skips matches whose blockIndex isn't
    /// in this map — those blocks still get scrolled to, just not
    /// underlined.
    ///
    /// The label pointer in each span fills in only after the row
    /// widgets are constructed; ``makeRows`` populates the offset
    /// / length, and the post-render walk attaches the Label.
    struct BlockTextSpan: Equatable {
        var labelPointer: OpaquePointer?
        let plainTextOffset: Int
        let plainTextLength: Int
    }
    private(set) var blockTextSpans: [Int: BlockTextSpan] = [:]

    /// One table cell's position in searchable-space paired with its
    /// rendered cell `Label` in the table's `GtkGrid`:
    /// - `searchableOffset` is the cell's start in the flat, `"\n"`-joined
    ///   searchable string the search engine matches against (see
    ///   ``MarkdownSearchEngine/searchableText(for:)``).
    /// - `length` is the cell's plain-text `Character` count.
    /// - `cellIndex` is the row-major index (`gridRow * columnCount + col`)
    ///   inside the table's `GtkGrid`, or `nil` for an extra cell in an
    ///   over-long ragged row beyond `headers.count`.
    /// - `labelPointer` fills in during ``attachWidgetPointersToBlockSpans``
    ///   once the grid's cell `Label`s exist.
    struct TableCellGeometry: Equatable {
        let searchableOffset: Int
        let length: Int
        let cellIndex: Int?
        var labelPointer: OpaquePointer?
    }

    /// Highlight mapping for a single table block: per-cell geometry
    /// translating a match in searchable-space directly into the matching
    /// cell `Label` and its cell-local `Character` range.
    struct TableHighlightSpan: Equatable {
        var cells: [TableCellGeometry]
    }
    private(set) var tableHighlightSpans: [Int: TableHighlightSpan] = [:]

    /// `GtkSourceBuffer` behind each rendered code block, keyed by
    /// the block's index in the original `[RenderedBlock]`. The
    /// match-highlight overlay applies tags to these buffers the
    /// same way the editor side highlights its own buffer — same
    /// `swifty-notes-search-match` / `*-active` tags from the
    /// CSpelling shim.
    private(set) var codeBlockBuffers: [Int: SourceBuffer] = [:]
    private var renderedBaseDirectory: URL?
    private var renderMode: RenderMode = .stacked
    private var virtualizedRows: [PreviewRow] = []
    private var virtualizedStore: ListStore?
    private var virtualizedSelection: NoSelection?
    private var virtualizedFactory: SignalListItemFactory?
    private var virtualizedListView: ListView?
    /// The list items that have a row widget now, for finding a row's widget.
    private var boundListItems: [OpaquePointer: ListItem] = [:]
    /// Grows with every scroll to a match, and stops the one before it.
    private var matchScrollGeneration = 0
    private var customTextLabel: Label?
    var debugForceVirtualizedRows = false
    var debugForceCustomTextLayout = false

    init(remoteImageLoader: @escaping PreviewRemoteImageLoadHandler = { url, completion in
        PreviewRemoteImageLoader.shared.loadImage(url, completion: completion)
    }) {
        _ = Self.previewCSS
        PreviewTypography.installGlobalStylesheet()
        self.remoteImageLoader = remoteImageLoader
        container = Box(orientation: .vertical, spacing: 20)
        container.setMargins(20)
        container.vexpand = true

        rootScroll = ScrolledWindow(child: container)
        rootScroll.setPolicy(horizontal: .never, vertical: .automatic)
        #if os(macOS)
        // GTK4-on-Quartz layers kinetic scrolling on top of macOS's own
        // trackpad inertia, producing visible double-acceleration jitter
        // when scrolling rendered markdown in split view. macOS only.
        rootScroll.kineticScrolling = false
        #else
        rootScroll.kineticScrolling = true
        #endif
        rootScroll.minContentWidth = PaneLayout.minimumPreviewWidth
        DesktopFontSettings.shared.observe(owner: self) { [weak self] in
            self?.scheduleMathFontRefresh()
        }
        // The formula budget depends on the window's scale — the surface's
        // own, which also follows fractional changes (125% → 200%) that the
        // integer scale-factor misses — and on the window's size.
        rootScroll.onNotify(.custom("scale-factor")) { [weak self] in
            self?.scheduleMathFontRefresh()
        }
        rootScroll.onRealize { [weak self] in
            self?.observeSurfaceScale()
        }
        for adjustment in [rootScroll.verticalAdjustment, rootScroll.horizontalAdjustment] {
            SignalHelper.onNotify(adjustment, property: .custom("page-size")) { [weak self] in
                self?.scheduleMathFontRefresh()
            }
        }
        retranslateAccessibility()
        rootScroll.overlayScrolling = false

        // Ctrl+scroll zoom (and the static typography stylesheet) target
        // the whole rendered preview through this CSS class on the root.
        rootScroll.addCSSClass(PreviewTypography.rootCSSClass)

        // The factory typography step: every preview renders at the
        // default 100 % zoom / 100 % line spacing until the owning
        // window's ``applyTypography`` swaps in the persisted step. The
        // classes keep the shipped line heights even for previews no
        // window has applied settings to yet.
        let factoryTypography = PreviewTypography.cssClasses(zoomPercent: 100, lineSpacingPercent: 100)
        appliedTypography = factoryTypography
        rootScroll.addCSSClass(factoryTypography.zoom)
        rootScroll.addCSSClass(factoryTypography.spacing)

        // The zoom gesture needs the raw modifier state of the event, which
        // the scroll signal does not hand over — so, like the Return-key
        // controller in MarkdownEditor, read it from the controller's
        // current event. Capture phase, before the ScrolledWindow scrolls.
        let zoomScrollController = EventControllerScroll(
            flags: GtkEventControllerScrollFlags(
                rawValue: GtkEventControllerScrollFlags.vertical.rawValue
                    | GtkEventControllerScrollFlags.discrete.rawValue,
            ),
        )
        zoomScrollController.propagationPhase = .capture
        let zoomScrollControllerPointer = zoomScrollController.opaquePointer
        zoomScrollController.onScroll { [weak self] _, deltaY in
            guard let self else { return false }
            let state = gtk_event_controller_get_current_event_state(zoomScrollControllerPointer)
            return self.handlePreviewZoomScroll(deltaY: deltaY, modifiers: state.rawValue)
        }
        rootScroll.addController(zoomScrollController)

        // Images are resized before the frame is laid out, not from inside
        // the layout as swift-adwaita's onSizeAllocate would do it. It's a single
        // integer compare per frame, only triggers a refresh when the
        // width actually changes, and avoids missing the case where
        // the user widens the preview pane beyond its initial width.
        rootScroll.addTickCallback { [weak self] in
            guard let self else { return false }
            let width = rootScroll.width
            if width > 0, width != lastObservedPreviewWidth {
                lastObservedPreviewWidth = width
                refreshBlockImageHeights()
            }
            return true
        }
    }

    var plainText: String {
        if lastRenderedBlocks.isEmpty {
            return "Nothing to preview yet.".localized
        }
        return lastRenderedBlocks.map(\.plainText)
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    var debugAnimatedImagePlayerCount: Int {
        animatedImagePlayers.count
    }

    /// How many `RenderedBlock`s the preview rendered in its last
    /// pass. Exposed for find/replace tests that assert
    /// `blockToRowIndex` covers every block.
    var debugLastRenderedBlockCount: Int {
        lastRenderedBlocks.count
    }

    /// The current `RenderedBlock` slice exposed for the
    /// PreviewSearchController to feed into MarkdownSearchEngine.
    /// Not a `debug*` API in the strictest sense — search runs in
    /// production — but kept off the public surface (internal) so
    /// it tracks alongside `lastRenderedBlocks` and isn't mistaken
    /// for stable history.
    var debugLastRenderedBlocks: [RenderedBlock] {
        lastRenderedBlocks
    }

    /// Test-only: which Label pointers currently carry highlight
    /// attributes from the find/replace bar. Lets the Phase B
    /// tests verify that apply/clear transitions touch the right
    /// labels.
    var debugHighlightedLabelPointers: Set<OpaquePointer> {
        highlightedLabelPointers
    }

    /// Test-only: which code-block blockIndexes currently carry
    /// highlight tags. Used by Phase C tests to confirm the
    /// SourceBuffer-tag overlay activates / clears at the right
    /// times.
    var debugHighlightedCodeBlockBlockIndexes: Set<Int> {
        Set(highlightedCodeBlockBuffers.keys)
    }

    /// Test-only: the exact substrings the most recent
    /// ``applySearchHighlights(matches:activeIndex:)`` painted on
    /// Label-backed blocks, captured from the live `label.text` at the
    /// resolved range. Lets tests assert the RIGHT substring got the
    /// background (not just that *some* label lit up) — essential for
    /// the table path, where the offset map translates between two
    /// coordinate spaces.
    var debugAppliedHighlightTexts: [String] {
        debugAppliedHighlights.map(\.text)
    }

    /// Test-only: just the active-match substrings from the most recent
    /// apply, so tests can confirm the active style lands on the right
    /// cell.
    var debugActiveHighlightTexts: [String] {
        debugAppliedHighlights.filter(\.isActive).map(\.text)
    }

    /// Perf-focused debug metric for tests and investigations: how many
    /// immediate block widgets the preview is currently asking GTK to
    /// lay out/snapshot.
    var debugTopLevelWidgetCount: Int {
        if debugUsesVirtualizedRows {
            return 1
        }
        return container.children().count
    }

    /// Recursive widget count of the preview subtree. Useful as a
    /// headless proxy for scenegraph growth while iterating on scroll
    /// performance work.
    var debugWidgetTreeCount: Int {
        if debugUsesVirtualizedRows, let root = rootScroll.child {
            return Self.widgetTreeCount(in: root)
        }
        return Self.widgetTreeCount(in: container)
    }

    var debugUsesVirtualizedRows: Bool {
        renderMode == .virtualized
    }

    var debugUsesCustomTextLayout: Bool {
        renderMode == .customText
    }

    private static func extractPlainText(from widget: Widget) -> String? {
        if let label = widget.tryCast(Label.self) {
            return label.text
        }
        if let sourceView = widget.tryCast(SourceView.self) {
            return sourceView.buffer.text
        }
        if let picture = widget.tryCast(Picture.self) {
            return picture.alternativeText
        }

        let nestedText = widget.children()
            .compactMap(extractPlainText(from:))
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return nestedText.isEmpty ? nil : nestedText
    }

    private static func widgetTreeCount(in widget: Widget) -> Int {
        1 + widget.children().reduce(0) { partialResult, child in
            partialResult + widgetTreeCount(in: child)
        }
    }

    func attach(to window: ApplicationWindow) {
        self.window = window
    }

    /// The window surface whose scale the preview follows (see the
    /// formula budget in ``PreviewMath``). Weak: a surface realized again
    /// may land where the old one was, and still needs a handler.
    private var observedSurface: GObjectWeakReference?

    private func observeSurfaceScale() {
        guard let native = gtk_widget_get_native(rootScroll.widgetPointer),
              let surface = gtk_native_get_surface(native)
        else { return }
        let pointer = UnsafeMutableRawPointer(surface)
        guard observedSurface?.withObject({ $0 == pointer }) != true else { return }
        observedSurface = GObjectWeakReference(pointer)
        SignalHelper.onNotify(GObjectRef(borrowing: pointer), property: .custom("scale")) { [weak self] in
            self?.scheduleMathFontRefresh()
        }
    }

    /// Re-applies the preview's own accessible label.
    ///
    /// Set once during construction, so a language change reaches it only if
    /// someone asks — the rendered content comes back through ``render``, the
    /// label does not.
    func retranslateAccessibility() {
        rootScroll.setAccessibleLabel("Markdown Preview".localized)
    }

    func render(blocks: [RenderedBlock], baseDirectory: URL? = nil) {
        MathRenderer.withParseBudget(MathParseBudgets.render) {
            renderWithinParseBudget(blocks: blocks, baseDirectory: baseDirectory)
        }
        schedulePostponedMathPass()
        // New labels are allocated on the next frames; formulas laid out
        // before that go by an estimated width.
        scheduleMathFontRefresh()
    }

    /// When a pass ran out of parse budget, its remaining formulas show their
    /// source; lay them out over the next frames, one budget per frame, until
    /// none is left.
    private func schedulePostponedMathPass() {
        let root = rootScroll.child ?? container
        guard !postponedMathPassScheduled, PreviewMath.hasPostponedFormulas(under: root) else { return }
        postponedMathPassScheduled = true
        var resumeAt = ContinuousClock.now
        rootScroll.addTickCallback { [weak self] in
            guard let self else { return false }
            // A pass that ran past its budget (one heavy formula, forced)
            // leaves as long again to the UI before the next.
            let started = ContinuousClock.now
            guard started >= resumeAt else { return true }
            let stillPostponed = MathRenderer.withParseBudget(MathParseBudgets.followUpFrame, guaranteeingProgress: true) {
                PreviewMath.layOutPostponedFormulas(under: rootScroll.child ?? container)
            }
            let spent = ContinuousClock.now - started
            resumeAt = FrameCatchUp.next(after: started, spent: spent, budget: MathParseBudgets.followUpFrame)
            reapplySearchHighlights()
            if !stillPostponed {
                postponedMathPassScheduled = false
            }
            return stillPostponed
        }
    }

    /// When the parse budget the row binds of this frame share runs out;
    /// the first bind of a frame starts it.
    private func bindParseDeadline() -> ContinuousClock.Instant {
        // A deadline well past is stale: the frame clock that clears it may
        // not be ticking (an unmapped preview).
        if let deadline = currentBindParseDeadline, ContinuousClock.now < deadline + .milliseconds(100) {
            return deadline
        }
        let deadline = ContinuousClock.now + MathParseBudgets.rowBindsPerFrame
        currentBindParseDeadline = deadline
        rootScroll.addTickCallback { [weak self] in
            self?.currentBindParseDeadline = nil
            return false
        }
        return deadline
    }

    private func renderWithinParseBudget(blocks: [RenderedBlock], baseDirectory: URL?) {
        let standardizedBaseDirectory = baseDirectory?.standardizedFileURL
        self.baseDirectory = standardizedBaseDirectory
        lastRenderedBlocks = blocks
        let rows = makeRows(from: blocks)
        let targetRenderMode = resolvedRenderMode(for: rows)

        guard !blocks.isEmpty else {
            clear()
            renderedBaseDirectory = standardizedBaseDirectory
            renderedRows = []
            renderMode = .stacked
            container.append(makeParagraph(text: .plain("Nothing to preview yet.".localized)))
            return
        }

        guard !shouldSkipRender(rows: rows, renderMode: targetRenderMode, baseDirectory: standardizedBaseDirectory) else {
            // `makeRows(from:)` above unconditionally reset
            // `blockTextSpans` / `tableHighlightSpans` / `codeBlockBuffers`
            // and repopulated them WITHOUT widget pointers. When we skip the
            // actual re-render (content unchanged) the existing row widgets
            // are still valid, so re-link the freshly-rebuilt spans to them —
            // otherwise every no-op re-render (e.g. refreshPreview on a view-
            // mode switch) silently drops the search-highlight label pointers
            // and the overlay stops painting.
            attachWidgetPointersToBlockSpans()
            return
        }

        if targetRenderMode == .customText, renderMode == .customText {
            updateCustomTextDocument(rows: rows)
            renderedRows = rows
            renderedBaseDirectory = standardizedBaseDirectory
            return
        }

        if canIncrementallyUpdate(
            to: rows,
            renderMode: targetRenderMode,
            baseDirectory: standardizedBaseDirectory,
        ) {
            if targetRenderMode == .virtualized {
                updateVirtualizedRows(to: rows)
            } else {
                updateNonVirtualizedRows(to: rows)
            }
            renderedRows = rows
            renderedBaseDirectory = standardizedBaseDirectory
            renderMode = targetRenderMode
            attachWidgetPointersToBlockSpans()
            return
        }

        clear()
        renderedRows = rows
        renderedBaseDirectory = standardizedBaseDirectory
        renderMode = targetRenderMode
        if targetRenderMode == .virtualized {
            renderVirtualized(rows: rows)
            return
        }
        if targetRenderMode == .customText {
            let label = makeCustomTextDocument(rows: rows)
            container.append(label)
            installMath(in: label, spans: rows.flatMap(\.mathSpans))
            return
        }

        for row in rows {
            let widget = makeWidget(for: row)
            container.append(widget)
            installMath(in: widget, for: row)
        }
        attachWidgetPointersToBlockSpans()
    }

    private func resolvedRenderMode(for rows: [PreviewRow]) -> RenderMode {
        guard !rows.isEmpty else { return .stacked }
        let forcedVirtualization = debugForceVirtualizedRows || (
            ProcessInfo.processInfo.environment["SWIFTY_NOTES_DEBUG_FORCE_VIRTUALIZED_PREVIEW"]
                .map { ["1", "true", "yes"].contains($0.lowercased()) } ?? false
        )
        if forcedVirtualization && rows.allSatisfy(\.supportsVirtualization) {
            return .virtualized
        }
        if shouldUseCustomTextLayout(rows) {
            return .customText
        }
        if shouldUseVirtualizedRows(rows) {
            return .virtualized
        }
        return .stacked
    }

    private func shouldSkipRender(rows: [PreviewRow], renderMode: RenderMode, baseDirectory: URL?) -> Bool {
        !renderedRows.isEmpty
            && renderedRows == rows
            && renderedBaseDirectory == baseDirectory
            && self.renderMode == renderMode
    }

    private func canIncrementallyUpdate(to newRows: [PreviewRow], renderMode: RenderMode, baseDirectory: URL?) -> Bool {
        !renderedRows.isEmpty
            && renderedBaseDirectory == baseDirectory
            && self.renderMode == renderMode
            && renderMode != .customText
            && renderedRows.allSatisfy(\.supportsIncrementalUpdate)
            && newRows.allSatisfy(\.supportsIncrementalUpdate)
    }

    private func makeRows(from blocks: [RenderedBlock]) -> [PreviewRow] {
        var rows: [PreviewRow] = []
        var index = 0
        // Reset before populating — a previous render may have
        // tracked an entirely different note.
        headingBlockToRowIndex = [:]
        blockToRowIndex = [:]
        blockTextSpans = [:]
        tableHighlightSpans = [:]
        codeBlockBuffers = [:]
        while index < blocks.count {
            let block = blocks[index]

            // Phase B.1: greedily coalesce a heading + its trailing
            // paragraphs into one ``richTextRun`` row. Each heading
            // STARTS a new run, so heading.y always equals row.y
            // (preserves outline scroll-spy precision). Lists,
            // blockquotes, code, tables, images, thematic breaks all
            // close the current run.
            if case let .heading(level, text) = block {
                let runStartRow = rows.count
                let headingStartBlock = index
                headingBlockToRowIndex[index] = runStartRow
                blockToRowIndex[index] = runStartRow
                var segments: [RichTextSegment] = [.heading(level: level, text: text)]
                var coalescedBlockIndices: [Int] = [index]
                index += 1
                // Text with formulas keeps a label of its own.
                while PreviewMath.mayShareLabel(text), index < blocks.count, case let .paragraph(pText) = blocks[index],
                      PreviewMath.mayShareLabel(pText)
                {
                    segments.append(.paragraph(text: pText))
                    blockToRowIndex[index] = runStartRow
                    coalescedBlockIndices.append(index)
                    index += 1
                }
                if segments.count == 1 {
                    // Heading with no trailing paragraph — keep the
                    // legacy `.heading` row so the incremental-update
                    // path (which special-cases heading-only rows)
                    // and the equality / Pango layout that the
                    // existing `.heading` widget builder uses stay
                    // unchanged in the common no-body-paragraph case.
                    rows.append(.heading(level: level, text: text))
                    recordSpansForSingleBlockLabel(blockIndex: headingStartBlock, plainText: text.plainText)
                } else {
                    rows.append(.richTextRun(segments))
                    recordSpansForCoalescedTextRow(blocks: blocks, indices: coalescedBlockIndices)
                }
                continue
            }

            if case .listItem = block {
                let listStartRow = rows.count
                var items: [ListPreviewItem] = []
                var listBlockIndices: [Int] = []
                while index < blocks.count {
                    guard case let .listItem(text, depth, marker, loose, taskIndex) = blocks[index] else { break }
                    items.append((text, depth, marker, loose, taskIndex))
                    blockToRowIndex[index] = listStartRow
                    listBlockIndices.append(index)
                    index += 1
                }
                rows.append(.list(items: items))
                recordSpansForListRow(items: items, indices: listBlockIndices)
                continue
            }

            if let textRunStart = makeTextRunWithMap(from: blocks, startingAt: &index, rowIndex: rows.count) {
                rows.append(textRunStart)
                continue
            }

            blockToRowIndex[index] = rows.count
            switch block {
            case let .paragraph(text), let .blockquote(text):
                recordSpansForSingleBlockLabel(blockIndex: index, plainText: text.plainText)
            case let .table(headers, tableRows, _):
                recordTableSpans(blockIndex: index, headers: headers, rows: tableRows)
            case let .math(tex):
                // Search sees the bare TeX; the label's plain text spells the
                // formula `$$tex$$` (its source when it does not draw), and a
                // hit inside a drawn formula highlights all of it.
                recordSpansForSingleBlockLabel(blockIndex: index, plainText: tex, offset: 2)
            default:
                break
            }
            rows.append(makeRow(for: block))
            index += 1
        }
        return rows
    }

    /// Like ``makeTextRun(from:startingAt:)`` but also records each
    /// consumed block's index → row mapping, so the preview-search
    /// controller can scroll back to any block within a coalesced
    /// paragraph or blockquote run.
    private func makeTextRunWithMap(
        from blocks: [RenderedBlock],
        startingAt index: inout Int,
        rowIndex: Int,
    ) -> PreviewRow? {
        let start = index
        guard let row = makeTextRun(from: blocks, startingAt: &index) else { return nil }
        let coalescedIndices = Array(start..<index)
        for consumedIndex in coalescedIndices {
            blockToRowIndex[consumedIndex] = rowIndex
        }
        recordSpansForCoalescedTextRow(blocks: blocks, indices: coalescedIndices)
        return row
    }

    // MARK: - blockTextSpans population (#27 Phase A)

    /// Records a `BlockTextSpan` for a row that renders into a
    /// single Label with one block's plain text starting at offset
    /// 0. Covers `heading`, `paragraph`, and `blockquote` blocks
    /// that didn't get coalesced into a multi-block run.
    private func recordSpansForSingleBlockLabel(blockIndex: Int, plainText: String, offset: Int = 0) {
        blockTextSpans[blockIndex] = BlockTextSpan(
            labelPointer: nil,
            plainTextOffset: offset,
            plainTextLength: plainText.count,
        )
    }

    /// Records spans for a `paragraphRun`, `richTextRun`, or
    /// `blockquoteRun` row — anywhere multiple `.paragraph` /
    /// `.heading` / `.blockquote` blocks share one Label, joined
    /// by `"\n\n"` (matches ``joinedMarkup`` and
    /// ``richTextRunMarkup``).
    private func recordSpansForCoalescedTextRow(blocks: [RenderedBlock], indices: [Int]) {
        let separatorLength = 2 // "\n\n"
        var runningOffset = 0
        for (position, blockIndex) in indices.enumerated() {
            let plainText = MarkdownSearchEngine.searchableText(for: blocks[blockIndex]) ?? ""
            blockTextSpans[blockIndex] = BlockTextSpan(
                labelPointer: nil,
                plainTextOffset: runningOffset,
                plainTextLength: plainText.count,
            )
            runningOffset += plainText.count
            if position < indices.count - 1 {
                runningOffset += separatorLength
            }
        }
    }

    /// Records spans for a `list` row when the row will render as
    /// a flat single Label (non-task items only — task lists with
    /// checkboxes use a Grid / Box layout per item, where there
    /// isn't a single Label to attach a span to, so they're left
    /// out of `blockTextSpans` deliberately). Mirrors the layout
    /// rules used by ``flatListMarkup``: per-line prefix is
    /// `depthIndent + marker + pad`, line separator is `\n` or
    /// `\n\n` for loose lists.
    private func recordSpansForListRow(items: [ListPreviewItem], indices: [Int]) {
        guard items.allSatisfy({ $0.taskIndex == nil }) else { return }
        let markers = items.map { displayMarker(for: $0.marker, depth: $0.depth) }
        let maxMarkerWidth = markers.map(\.count).max() ?? 1
        let padTarget = maxMarkerWidth + 2
        let lineSeparatorLength = items.contains(where: \.loose) ? 2 : 1
        var runningOffset = 0
        for (position, item) in items.enumerated() {
            let marker = markers[position]
            let padCount = max(padTarget - marker.count, 1)
            let depthIndentCount = item.depth > 0 ? item.depth * 2 : 0
            let prefixLength = depthIndentCount + marker.count + padCount
            let itemPlainText = item.text.plainText
            blockTextSpans[indices[position]] = BlockTextSpan(
                labelPointer: nil,
                plainTextOffset: runningOffset + prefixLength,
                plainTextLength: itemPlainText.count,
            )
            runningOffset += prefixLength + itemPlainText.count
            if position < items.count - 1 {
                runningOffset += lineSeparatorLength
            }
        }
    }

    /// Records the per-cell highlight geometry for a table block. The
    /// `labelPointer` on each cell fills in later in
    /// ``attachWidgetPointersToBlockSpans`` once the grid's cell Labels exist.
    private func recordTableSpans(
        blockIndex: Int,
        headers: [RenderedText],
        rows: [[RenderedText]],
    ) {
        let cells = Self.tableCellGeometries(headers: headers, rows: rows)
        tableHighlightSpans[blockIndex] = TableHighlightSpan(cells: cells)
    }

    /// Walks the rendered row widgets and writes Label pointers
    /// into the matching ``blockTextSpans`` entries (so the
    /// highlight overlay knows which Label to apply Pango
    /// attributes to) plus retains code-block ``SourceBuffer``
    /// references in ``codeBlockBuffers`` (so the editor's tag
    /// helpers can apply highlight tags inside code blocks).
    ///
    /// Called after every render path that mutates
    /// ``container.children()`` — fresh stacked render and
    /// in-place incremental update. Virtualized + custom-text
    /// modes skip highlighting (deliberate: virtualized realizes
    /// rows lazily, custom-text replaces the per-row tree with a
    /// single Label not suitable for per-block highlighting).
    func attachWidgetPointersToBlockSpans() {
        guard renderMode == .stacked else { return }
        let children = container.children()
        guard children.count == renderedRows.count else { return }
        for (rowIndex, row) in renderedRows.enumerated() {
            let widget = children[rowIndex]
            if let labelPointer = Self.locateTargetLabelPointer(in: widget, for: row) {
                for (blockIndex, var span) in blockTextSpans
                where blockToRowIndex[blockIndex] == rowIndex
                {
                    span.labelPointer = labelPointer
                    blockTextSpans[blockIndex] = span
                }
            }
            if case .codeBlock = row, let buffer = Self.locateCodeBlockBuffer(in: widget) {
                for (blockIndex, mappedRow) in blockToRowIndex where mappedRow == rowIndex {
                    codeBlockBuffers[blockIndex] = buffer
                }
            }
            if case .table = row {
                let labelPointers = Self.locateTableCellLabelPointers(in: widget)
                for (blockIndex, mappedRow) in blockToRowIndex
                where mappedRow == rowIndex && tableHighlightSpans[blockIndex] != nil
                {
                    if var span = tableHighlightSpans[blockIndex] {
                        for index in span.cells.indices {
                            if let cellIndex = span.cells[index].cellIndex,
                               cellIndex < labelPointers.count
                            {
                                span.cells[index].labelPointer = labelPointers[cellIndex]
                            } else {
                                span.cells[index].labelPointer = nil
                            }
                        }
                        tableHighlightSpans[blockIndex] = span
                    }
                }
            }
        }
    }

    /// The cell Labels inside a table card, in row-major attachment order.
    /// ``makeTable`` builds `Overlay(.card) → Box → ScrolledWindow → Viewport
    /// → Grid` and tags every cell Label with the `preview-table-body` CSS
    /// class.
    private static func locateTableCellLabelPointers(in widget: Widget) -> [OpaquePointer] {
        var result: [OpaquePointer] = []
        if let label = widget.tryCast(Label.self), label.hasCSSClass("preview-table-body") {
            result.append(label.opaquePointer)
            return result
        }
        for child in widget.children() {
            result += locateTableCellLabelPointers(in: child)
        }
        return result
    }

    private static func locateTargetLabelPointer(in widget: Widget, for row: PreviewRow) -> OpaquePointer? {
        switch row {
        case .heading, .paragraphRun, .richTextRun:
            return widget.tryCast(Label.self)?.opaquePointer
        case .blockquoteRun:
            // Box → [Separator, Label]; the Label is the last child.
            guard let box = widget.tryCast(Box.self) else { return nil }
            for child in box.children().reversed() {
                if let label = child.tryCast(Label.self) {
                    return label.opaquePointer
                }
            }
            return nil
        case .list:
            // Flat non-task list renders as a single Label; task /
            // nested-task lists return a Box and don't get
            // per-block spans (Phase A intentionally skips them).
            return widget.tryCast(Label.self)?.opaquePointer
        case .math:
            // ScrolledWindow → Viewport → Label.
            var current: Widget? = widget.tryCast(ScrolledWindow.self)?.child
            while let candidate = current {
                if let label = candidate.tryCast(Label.self) { return label.opaquePointer }
                current = candidate.firstChild
            }
            return nil
        default:
            return nil
        }
    }

    private static func locateCodeBlockBuffer(in widget: Widget) -> SourceBuffer? {
        guard let overlay = widget.tryCast(Overlay.self) else { return nil }
        guard let inner = overlay.child?.tryCast(Box.self) else { return nil }
        for child in inner.children() {
            if let scroll = child.tryCast(ScrolledWindow.self),
               let view = scroll.child?.tryCast(SourceView.self)
            {
                return view.buffer
            }
        }
        return nil
    }

    // MARK: - Search highlight overlay (#27 Phase B)

    /// Labels that currently carry a PangoAttrList from a previous
    /// `applySearchHighlights` call. Used so the next apply can
    /// clear stale labels (those no longer in the new match set)
    /// without touching every label in the preview — O(affected),
    /// not O(all rows).
    private var highlightedLabelPointers: Set<OpaquePointer> = []

    /// Code-block buffers that currently carry GtkTextTags from a
    /// previous `applySearchHighlights` call — same role as
    /// `highlightedLabelPointers`, just for the SourceBuffer-backed
    /// code-block side of the overlay.
    private var highlightedCodeBlockBuffers: [Int: SourceBuffer] = [:]

    /// Memoization key for ``applySearchHighlights``. Typing one
    /// character at a time in the find bar produces a stream of
    /// calls — most of them with identical (matches, activeIndex)
    /// once the controller debounces. Skipping a no-op call here
    /// keeps the Pango attribute traffic flat: the slow path
    /// (allocating attribute lists + walking the matches per
    /// label) only runs when something has actually changed.
    private var lastAppliedMatches: [PreviewMatch] = []
    private var lastAppliedActiveIndex: Int?
    private var lastAppliedNonEmpty: Bool = false
    private(set) var debugHighlightApplyCount: Int = 0

    /// Substrings painted by the most recent label-highlight pass,
    /// captured for ``debugAppliedHighlightTexts`` /
    /// ``debugActiveHighlightTexts``. Always maintained (not behind a
    /// compilation flag) but only ever read by tests; the cost is an
    /// array of the painted cell substrings, rebuilt per apply and reset
    /// on clear, so it never grows unbounded.
    private var debugAppliedHighlights: [(text: String, isActive: Bool)] = []

    #if DEBUG
    /// For each forced layout-rebuild in the most recent apply pass,
    /// records whether the label's markup was observed empty *after* the
    /// blanking write (read back live from GTK). The stale-highlight fix
    /// depends on that empty write actually landing — a regression that
    /// reverts it to a same-string `set_markup` no-op records `false`
    /// here. Reset at the start of every non-memoized apply pass.
    private(set) var debugMarkupRebuildBlankReads: [Bool] = []

    /// Whether the formula font refresh is still checking frames.
    var debugMathFontRefreshPending: Bool {
        mathFontRefreshScheduled
    }
    #endif

    /// Apply yellow-background Pango attributes over the rendered
    /// labels for each match, plus a saturated-orange + bold style
    /// for the match at `activeDisplayIndex` (0-based into
    /// `matches`). Layers ON TOP of the existing Pango markup that
    /// `label.markup = ...` already parsed — no widget rebuilds,
    /// no markup mutation. Reversible via ``clearSearchHighlights``.
    ///
    /// Matches whose blockIndex has no Label/table/code mapping are
    /// silently skipped (task lists, etc — blocks with no single-Label
    /// surface to paint). The caller's step navigation still scrolls
    /// there; we just don't underline.
    func applySearchHighlights(matches: [PreviewMatch], activeIndex: Int?) {
        // Memoization: re-running apply with the exact same
        // matches + active index is a no-op visually. Skip the
        // grouping + attribute allocation entirely. (Phase E:
        // protects the typing path from O(matches) work per
        // keystroke once the bar's debounced.)
        if matches == lastAppliedMatches,
           activeIndex == lastAppliedActiveIndex,
           lastAppliedNonEmpty == !matches.isEmpty
        {
            return
        }
        debugHighlightApplyCount += 1
        lastAppliedMatches = matches
        lastAppliedActiveIndex = activeIndex
        lastAppliedNonEmpty = !matches.isEmpty
        #if DEBUG
        debugMarkupRebuildBlankReads = []
        #endif

        // Group matches into two buckets: Label-backed (Pango
        // attribute overlay) and code-block-backed (SourceBuffer
        // tag overlay). The dual path is identical in spirit to
        // the editor side — same colours, same active style —
        // applied through the medium that fits each block kind.
        //
        // Label hits are resolved to Character ranges in the target
        // Label's text up front, so single-Label blocks (heading,
        // paragraph, blockquote, list) and table cells share one apply
        // + clear path — table labels land in `highlightedLabelPointers`
        // like any other, so the stale-clear below covers them too.
        var labelHits: [OpaquePointer: [ResolvedLabelHit]] = [:]
        var codeHits: [Int: [(match: PreviewMatch, isActive: Bool)]] = [:]
        for (index, match) in matches.enumerated() {
            let isActive = (index == activeIndex)
            if let resolved = resolveLabelHit(for: match, isActive: isActive) {
                labelHits[resolved.labelPointer, default: []].append(resolved.hit)
                continue
            }
            if codeBlockBuffers[match.blockIndex] != nil {
                codeHits[match.blockIndex, default: []].append((match, isActive: isActive))
            }
        }

        let newHighlightedLabels = Set(labelHits.keys)
        for labelPointer in highlightedLabelPointers where !newHighlightedLabels.contains(labelPointer) {
            clearLabelOverlay(labelPointer)
        }
        highlightedLabelPointers = newHighlightedLabels
        debugAppliedHighlights = []
        for (labelPointer, hits) in labelHits {
            applyAttributes(forLabel: labelPointer, hits: hits)
        }

        let newHighlightedBuffers = Set(codeHits.keys)
        for (blockIndex, buffer) in highlightedCodeBlockBuffers where !newHighlightedBuffers.contains(blockIndex) {
            clearTags(on: buffer)
        }
        highlightedCodeBlockBuffers = [:]
        for (blockIndex, hits) in codeHits {
            guard let buffer = codeBlockBuffers[blockIndex] else { continue }
            applyTags(on: buffer, hits: hits)
            highlightedCodeBlockBuffers[blockIndex] = buffer
        }
    }

    /// Drop any active highlight attributes / tags so the preview
    /// reads as if nobody had ever searched. Called when the
    /// preview's search bar closes.
    func clearSearchHighlights() {
        for labelPointer in highlightedLabelPointers {
            clearLabelOverlay(labelPointer)
        }
        highlightedLabelPointers = []
        debugAppliedHighlights = []
        for buffer in highlightedCodeBlockBuffers.values {
            clearTags(on: buffer)
        }
        highlightedCodeBlockBuffers = [:]
        // Reset the memoization key so a subsequent apply with the
        // exact pre-clear matches doesn't get swallowed as "same
        // as last".
        lastAppliedMatches = []
        lastAppliedActiveIndex = nil
        lastAppliedNonEmpty = false
    }

    /// Apply highlight tags to a single code-block buffer using
    /// the same C shim helpers the editor uses, so the visual
    /// styling stays consistent across panes.
    private func applyTags(on buffer: SourceBuffer, hits: [(match: PreviewMatch, isActive: Bool)]) {
        let bufferPointer = UnsafeMutableRawPointer(buffer.opaquePointer)
        let matchTag = swifty_notes_search_create_match_tag(bufferPointer)
        let activeTag = swifty_notes_search_create_active_tag(bufferPointer)
        swifty_notes_search_clear_tags(bufferPointer, matchTag, activeTag)
        for (match, isActive) in hits {
            let blockText = match.blockText
            let startOffset = blockText.textBufferOffset(of: match.range.lowerBound)
            let endOffset = blockText.textBufferOffset(of: match.range.upperBound)
            let tag = isActive ? activeTag : matchTag
            guard let tag else { continue }
            swifty_notes_search_apply_tag(
                bufferPointer,
                tag,
                Int32(startOffset),
                Int32(endOffset),
            )
        }
    }

    private func clearTags(on buffer: SourceBuffer) {
        let bufferPointer = UnsafeMutableRawPointer(buffer.opaquePointer)
        let matchTag = swifty_notes_search_create_match_tag(bufferPointer)
        let activeTag = swifty_notes_search_create_active_tag(bufferPointer)
        swifty_notes_search_clear_tags(bufferPointer, matchTag, activeTag)
    }

    // Highlight colours, shared with the editor side's
    // `swifty-notes-search-match` / `*-active` GtkTextTags so a
    // match looks the same on both panes.
    private static let matchBackground = RGBA(red: 0xFF / 255, green: 0xF5 / 255, blue: 0x9D / 255)
    private static let matchForeground = RGBA(red: 0x1E / 255, green: 0x1E / 255, blue: 0x1E / 255)
    private static let activeMatchBackground = RGBA(red: 0xF9 / 255, green: 0xA8 / 255, blue: 0x25 / 255)

    /// A match resolved to a `Character` range in a specific Label's
    /// plain text — the common currency that lets single-Label blocks
    /// and table cells flow through one apply path. `charStart`/`charEnd`
    /// index into `label.text`.
    private struct ResolvedLabelHit: Equatable {
        let charStart: Int
        let charEnd: Int
        let isActive: Bool
    }

    /// Translate a match into the Label and `Character` range that should
    /// carry its highlight, or `nil` if the match has no single-Label
    /// surface (code blocks, unmapped blocks) or can't be placed.
    private func resolveLabelHit(
        for match: PreviewMatch,
        isActive: Bool,
    ) -> (labelPointer: OpaquePointer, hit: ResolvedLabelHit)? {
        let local = match.characterRange
        if let span = blockTextSpans[match.blockIndex],
           let labelPointer = span.labelPointer
        {
            return (labelPointer, ResolvedLabelHit(
                charStart: span.plainTextOffset + local.lowerBound,
                charEnd: span.plainTextOffset + local.upperBound,
                isActive: isActive,
            ))
        }
        guard let (cell, range) = tableCell(containing: match),
              let labelPointer = cell.labelPointer
        else { return nil }
        return (labelPointer, ResolvedLabelHit(
            charStart: range.lowerBound,
            charEnd: range.upperBound,
            isActive: isActive,
        ))
    }

    /// The rendered table cell a match lies in, and the match's `Character`
    /// range within that cell's text.
    ///
    /// The match must lie entirely within one rendered cell. A cross-cell
    /// match (only reachable via a regex / newline query, since cells are
    /// "\n"-joined) or a match in an over-long row's extra cell has no cell
    /// Label, so it is `nil` — step navigation still scrolls to the table.
    private func tableCell(containing match: PreviewMatch) -> (cell: TableCellGeometry, range: Range<Int>)? {
        let local = match.characterRange
        guard let cell = tableHighlightSpans[match.blockIndex]?.cells.first(where: {
            $0.cellIndex != nil
                && local.lowerBound >= $0.searchableOffset
                && local.upperBound <= $0.searchableOffset + $0.length
        }) else { return nil }
        return (cell, local.lowerBound - cell.searchableOffset ..< local.upperBound - cell.searchableOffset)
    }

    private func applyAttributes(
        forLabel labelPointer: OpaquePointer,
        hits: [ResolvedLabelHit],
    ) {
        // swift-adwaita's `TextAttributes` range helpers take a Swift
        // `Range<String.Index>` over the label's plain text and do the
        // UTF-8 byte-offset translation + boundary validation
        // internally — so the preview no longer hand-rolls
        // `pango_attr_*_new` + manual `String.utf8.distance` (that
        // boilerplate moved into the library). `label.text` returns
        // exactly the plain text Pango lays out (markup tags stripped),
        // which is the coordinate space the resolved char offsets live in.
        let label = Label(borrowing: UnsafeMutableRawPointer(labelPointer))
        let plainText = label.text
        let totalChars = plainText.count
        let attributes = TextAttributes()

        for hit in hits {
            // Hit offsets count formulas as their `$tex$` source; the label
            // draws each formula as one character.
            let charStart = PreviewMath.labelOffset(forPlainOffset: hit.charStart, in: labelPointer, isRangeEnd: false)
            let charEnd = PreviewMath.labelOffset(forPlainOffset: hit.charEnd, in: labelPointer, isRangeEnd: true)
            // Re-validate every resolved range against the live label text
            // so any residual offset drift degrades to "no highlight"
            // rather than an out-of-bounds index crash.
            guard charStart >= 0, charEnd <= totalChars, charStart < charEnd else { continue }
            let startIndex = plainText.index(plainText.startIndex, offsetBy: charStart)
            let endIndex = plainText.index(plainText.startIndex, offsetBy: charEnd)
            let range = startIndex..<endIndex
            debugAppliedHighlights.append((text: String(plainText[range]), isActive: hit.isActive))

            attributes.addBackgroundColor(Self.matchBackground, range: range, in: plainText)
            attributes.addForegroundColor(Self.matchForeground, range: range, in: plainText)
            if hit.isActive {
                attributes.addBackgroundColor(Self.activeMatchBackground, range: range, in: plainText)
                attributes.addBold(range: range, in: plainText)
            }
        }

        // Force a layout rebuild before installing the new attributes. On a
        // use-markup GtkLabel, `gtk_label_set_attributes` alone does NOT
        // reliably invalidate the cached PangoLayout — replacing an existing
        // highlight overlay leaves the OLD highlight painted even though the
        // attribute list is correct.
        PreviewMath.appendShapes(of: labelPointer, to: attributes)
        forceMarkupLayoutRebuild(label)
        label.attributes = attributes
    }

    /// Remove any search-highlight overlay from a label, forcing GTK to
    /// repaint. Setting `attributes = nil` is not enough on a use-markup
    /// label (the stale overlay stays painted), so we rebuild the layout.
    /// Shared by the stale-label sweep in
    /// ``applySearchHighlights(matches:activeIndex:)`` and by
    /// ``clearSearchHighlights()``.
    private func clearLabelOverlay(_ labelPointer: OpaquePointer) {
        let label = Label(borrowing: UnsafeMutableRawPointer(labelPointer))
        // A label that draws formulas keeps their shapes.
        if PreviewMath.drawsFormulas(labelPointer) {
            let formulaShapes = TextAttributes()
            PreviewMath.appendShapes(of: labelPointer, to: formulaShapes)
            label.attributes = formulaShapes
        } else {
            label.attributes = nil
        }
        forceMarkupLayoutRebuild(label)
    }

    /// Force GTK to rebuild a use-markup label's cached PangoLayout by
    /// toggling its markup through `""` and back. `gtk_label_set_markup`
    /// with the SAME string is a no-op, so the empty write is what makes
    /// GTK drop the stale overlay; `queue_draw` / `queue_resize` alone do
    /// not. Synchronous, so the blank flash is never visible.
    private func forceMarkupLayoutRebuild(_ label: Label) {
        let markup = label.markup
        label.markup = ""
        #if DEBUG
        // Read the live value back so a test can prove the label really
        // blanked — a regression that drops the empty write records `false`.
        debugMarkupRebuildBlankReads.append(label.markup.isEmpty)
        #endif
        label.markup = markup
        // Setting the markup resets the accessible label to the text, which
        // spells each formula as U+FFFC.
        PreviewMath.restoreAccessibleLabel(of: label)
    }

    /// For a text the reader has not seen: it opens at the top, and a scroll to
    /// something in the previous one stops.
    func scrollToTop() {
        matchScrollGeneration += 1
        for adjustment in [rootScroll.verticalAdjustment, rootScroll.horizontalAdjustment] {
            adjustment.value = adjustment.lower
        }
    }

    // MARK: - Scrolling to a match

    /// Scrolls a search match into view, unless it is there already.
    func scrollToMatch(_ match: PreviewMatch) {
        matchScrollGeneration += 1
        guard let rowIndex = blockToRowIndex[match.blockIndex] else { return }
        if renderMode != .virtualized, let band = verticalBand(of: match, inRow: rowIndex) {
            // Smooth-scroll matches the outline's jump animation (#26 phase 7
            // polish) so stepping through preview matches feels consistent
            // with the rest of the app.
            if let target = scrollTarget(revealing: band) {
                OutlineNavigation.smoothScroll(rootScroll.verticalAdjustment, to: target, widget: rootScroll)
            }
            return
        }
        // The rows are not laid out yet, or a long note only has widgets for
        // the rows around the visible ones, and guesses the height of the
        // others. Come closer on every frame until the match stays in view.
        if renderMode == .virtualized, verticalBand(of: match, inRow: rowIndex) == nil {
            virtualizedListView?.scrollTo(rowIndex)
        }
        let generation = matchScrollGeneration
        var framesLeft = 30
        var framesInView = 0
        rootScroll.addTickCallback { [weak self] in
            guard let self, generation == matchScrollGeneration, framesLeft > 0 else { return false }
            framesLeft -= 1
            guard let band = verticalBand(of: match, inRow: rowIndex) else { return true }
            guard let target = scrollTarget(revealing: band) else {
                framesInView += 1
                return framesInView < 3
            }
            framesInView = 0
            rootScroll.verticalAdjustment.value = target
            return true
        }
    }

    /// Where to scroll to see `band`, or `nil` if it is in view.
    private func scrollTarget(revealing band: ClosedRange<Double>) -> Double? {
        let adjustment = rootScroll.verticalAdjustment
        let margin = OutlineNavigation.scrollMarginTopPx
        let target: Double
        if band.lowerBound < adjustment.value {
            target = band.lowerBound - margin
        } else if band.upperBound > adjustment.value + adjustment.pageSize {
            // The top wins if the band is taller than the view.
            target = min(band.upperBound + margin - adjustment.pageSize, band.lowerBound - margin)
        } else {
            return nil
        }
        let clamped = max(adjustment.lower, min(target, adjustment.upper - adjustment.pageSize))
        return abs(clamped - adjustment.value) > 0.5 ? clamped : nil
    }

    /// The top and bottom of a match, in the coordinates of the scroll
    /// position. A match that cannot be placed inside its row stands for the
    /// whole row; `nil` means that the row is not laid out.
    private func verticalBand(of match: PreviewMatch, inRow rowIndex: Int) -> ClosedRange<Double>? {
        guard renderedRows.indices.contains(rowIndex) else { return nil }
        let content: Widget
        let rowWidget: Widget
        let contentTop: Double
        switch renderMode {
        case .stacked:
            let children = container.children()
            guard children.indices.contains(rowIndex) else { return nil }
            (content, rowWidget, contentTop) = (container, children[rowIndex], Double(container.marginTop))
        case .customText:
            guard let label = customTextLabel, label.height > 0 else { return nil }
            guard let offset = customTextOffset(ofBlock: match.blockIndex) else { return nil }
            let local = match.characterRange
            return Self.verticalBand(
                of: offset + local.lowerBound ..< offset + local.upperBound,
                in: label,
                relativeTo: container,
            )?.shifted(by: Double(container.marginTop))
        case .virtualized:
            guard let listView = virtualizedListView,
                  let wrapper = boundListItems.values.first(where: { $0.position == rowIndex })?.child,
                  let widget = wrapper.firstChild
            else { return nil }
            (content, rowWidget, contentTop) = (listView, widget, rootScroll.verticalAdjustment.value)
        }
        guard rowWidget.height > 0 else { return nil }
        let band = verticalBand(of: match, inRow: rowIndex, widget: rowWidget, relativeTo: content)
            ?? Self.verticalBand(of: rowWidget, relativeTo: content)
        return band?.shifted(by: contentTop)
    }

    private func verticalBand(
        of match: PreviewMatch,
        inRow rowIndex: Int,
        widget: Widget,
        relativeTo content: Widget,
    ) -> ClosedRange<Double>? {
        let row = renderedRows[rowIndex]
        switch row {
        case .codeBlock:
            guard let view = Self.firstDescendant(SourceView.self, in: widget) else { return nil }
            let textView = UnsafeMutablePointer<GtkTextView>(view.opaquePointer)
            var iter = GtkTextIter()
            gtk_text_buffer_get_iter_at_offset(
                gtk_text_view_get_buffer(textView),
                &iter,
                gint(match.blockText.textBufferOffset(of: match.range.lowerBound)),
            )
            var rect = GdkRectangle()
            gtk_text_view_get_iter_location(textView, &iter, &rect)
            var y: gint = 0
            gtk_text_view_buffer_to_window_coords(textView, GTK_TEXT_WINDOW_WIDGET, rect.x, rect.y, nil, &y)
            return Self.verticalBand(from: Double(y), height: Double(rect.height), in: view, relativeTo: content)
        case let .list(items) where items.contains { $0.taskIndex != nil }:
            // A marker label and a text label for each item, in order.
            let itemIndex = match.blockIndex - (blockToRowIndex.filter { $0.value == rowIndex }.keys.min() ?? 0)
            let labels = Self.labels(in: widget)
            guard labels.indices.contains(itemIndex * 2 + 1) else { return nil }
            return Self.verticalBand(of: match.characterRange, in: labels[itemIndex * 2 + 1], relativeTo: content)
        case .table:
            // Virtualized rows have no stored label pointers, so the cell is
            // looked up in the realized widget.
            let pointers = Self.locateTableCellLabelPointers(in: widget)
            guard let (cell, range) = tableCell(containing: match),
                  let cellIndex = cell.cellIndex,
                  pointers.indices.contains(cellIndex)
            else { return nil }
            return Self.verticalBand(of: range, in: Label(borrowing: UnsafeMutableRawPointer(pointers[cellIndex])), relativeTo: content)
        default:
            guard let pointer = Self.locateTargetLabelPointer(in: widget, for: row),
                  let span = blockTextSpans[match.blockIndex]
            else { return nil }
            let local = match.characterRange
            let range = span.plainTextOffset + local.lowerBound ..< span.plainTextOffset + local.upperBound
            return Self.verticalBand(of: range, in: Label(borrowing: UnsafeMutableRawPointer(pointer)), relativeTo: content)
        }
    }

    /// The lines of `label` that the `Character` range covers. The range
    /// counts formulas as their source, like the search does.
    private static func verticalBand(of range: Range<Int>, in label: Label, relativeTo content: Widget) -> ClosedRange<Double>? {
        let text = label.text
        let start = PreviewMath.labelOffset(forPlainOffset: range.lowerBound, in: label.opaquePointer, isRangeEnd: false)
        let end = PreviewMath.labelOffset(forPlainOffset: range.upperBound, in: label.opaquePointer, isRangeEnd: true)
        guard let layout = gtk_label_get_layout(label.opaquePointer),
              let from = text.index(text.startIndex, offsetBy: start, limitedBy: text.endIndex),
              let to = text.index(text.startIndex, offsetBy: max(start, end - 1), limitedBy: text.endIndex)
        else { return nil }
        var first = PangoRectangle()
        var last = PangoRectangle()
        pango_layout_index_to_pos(layout, Int32(text.utf8.distance(from: text.startIndex, to: from)), &first)
        pango_layout_index_to_pos(layout, Int32(text.utf8.distance(from: text.startIndex, to: to)), &last)
        var layoutTop: gint = 0
        gtk_label_get_layout_offsets(label.opaquePointer, nil, &layoutTop)
        let scale = Double(PANGO_SCALE)
        let top = Double(first.y) / scale
        let bottom = Double(last.y + last.height) / scale
        return verticalBand(from: Double(layoutTop) + top, height: max(0, bottom - top), in: label, relativeTo: content)
    }

    private static func verticalBand(of widget: Widget, relativeTo content: Widget) -> ClosedRange<Double>? {
        verticalBand(from: 0, height: Double(widget.height), in: widget, relativeTo: content)
    }

    private static func verticalBand(
        from top: Double,
        height: Double,
        in widget: Widget,
        relativeTo content: Widget,
    ) -> ClosedRange<Double>? {
        var point = graphene_point_t(x: 0, y: Float(top))
        var translated = graphene_point_t()
        guard gtk_widget_compute_point(widget.widgetPointer, content.widgetPointer, &point, &translated) != 0 else { return nil }
        return Double(translated.y) ... Double(translated.y) + height
    }

    /// Where the text of a block starts in the one label of a custom text
    /// document, counted in Characters. Mirrors ``customTextMarkup(for:)``.
    private func customTextOffset(ofBlock target: Int) -> Int? {
        var offset = 0
        var block = 0
        /// Whether the block that starts here, after `prefix`, is the target.
        func advance(prefix: Int = 0, text: RenderedText) -> Bool {
            offset += prefix
            if block == target { return true }
            offset += text.plainText.count
            block += 1
            return false
        }
        for row in renderedRows {
            switch row {
            case let .heading(_, text):
                if advance(text: text) { return offset }
            case let .paragraphRun(texts):
                for (index, text) in texts.enumerated() where advance(prefix: index > 0 ? 2 : 0, text: text) {
                    return offset
                }
            case let .richTextRun(segments):
                for (index, segment) in segments.enumerated() {
                    switch segment {
                    case let .heading(_, text), let .paragraph(text):
                        if advance(prefix: index > 0 ? 2 : 0, text: text) { return offset }
                    }
                }
            case let .blockquoteRun(texts):
                // "│ " before each quote.
                for (index, text) in texts.enumerated() where advance(prefix: index > 0 ? 4 : 2, text: text) {
                    return offset
                }
            case let .list(items):
                for (index, item) in items.enumerated() {
                    let separator = index == 0 ? 0 : item.loose ? 2 : 1
                    let marker = item.depth * 2 + displayMarker(for: item.marker, depth: item.depth).count + 1
                    if advance(prefix: separator + marker, text: item.text) { return offset }
                }
            case .thematicBreak:
                offset += Self.customTextRule.count
                block += 1
            case .codeBlock, .table, .image, .imageGroup, .math:
                block += 1
            }
            offset += 2
        }
        return nil
    }

    private static func firstDescendant<W: Widget>(_ type: W.Type, in widget: Widget) -> W? {
        if let found = widget.tryCast(type) { return found }
        for child in widget.children() {
            if let found = firstDescendant(type, in: child) { return found }
        }
        return nil
    }

    private static func labels(in widget: Widget) -> [Label] {
        if let label = widget.tryCast(Label.self) { return [label] }
        return widget.children().flatMap(labels(in:))
    }

    private func forgetHighlightedLabels(under widget: Widget) {
        if let label = widget.tryCast(Label.self) {
            highlightedLabelPointers.remove(label.opaquePointer)
        }
        for child in widget.children() {
            forgetHighlightedLabels(under: child)
        }
    }

    private func shouldUseVirtualizedRows(_ rows: [PreviewRow]) -> Bool {
        let forcedByEnvironment = ProcessInfo.processInfo.environment["SWIFTY_NOTES_DEBUG_FORCE_VIRTUALIZED_PREVIEW"]
            .map { ["1", "true", "yes"].contains($0.lowercased()) } ?? false
        let forced = debugForceVirtualizedRows || forcedByEnvironment
        let wantsVirtualization = forced || rows.count >= 120
        return wantsVirtualization && rows.allSatisfy(\.supportsVirtualization)
    }

    private func shouldUseCustomTextLayout(_ rows: [PreviewRow]) -> Bool {
        let forcedByEnvironment = ProcessInfo.processInfo.environment["SWIFTY_NOTES_DEBUG_FORCE_CUSTOM_TEXT_PREVIEW"]
            .map { ["1", "true", "yes"].contains($0.lowercased()) } ?? false
        let forced = debugForceCustomTextLayout || forcedByEnvironment
        // A note with formulas keeps a label per block: here the label
        // would be the whole note (see PreviewMath.drawnFormulaBudget).
        let wantsCustomTextLayout = forced || (rows.count >= 160 && rows.allSatisfy { $0.mathSpans.isEmpty })
        return wantsCustomTextLayout && rows.allSatisfy(\.supportsCustomTextLayout)
    }

    private func renderVirtualized(rows: [PreviewRow]) {
        virtualizedRows = rows

        let store = ListStore()
        for _ in rows {
            store.appendPlaceholder()
        }

        let factory = SignalListItemFactory()
        factory.onBind { [weak self] listItem in
            guard let self else { return }
            let position = listItem.position
            guard position >= 0, position < virtualizedRows.count else {
                listItem.child = nil
                return
            }
            let row = virtualizedRows[position]
            let widget = makeVirtualizedRowWidget(
                for: row,
                isFirst: position == 0,
                isLast: position == virtualizedRows.count - 1,
            )
            listItem.child = widget
            boundListItems[listItem.opaquePointer] = listItem
            // Every bind builds a fresh widget; formulas come from the cache,
            // and the binds of one frame share one parse budget.
            MathRenderer.withParseBudget(max(.zero, bindParseDeadline() - .now)) {
                installMath(in: widget, for: row)
            }
            schedulePostponedMathPass()
            if !row.mathSpans.isEmpty {
                scheduleMathFontRefresh()
            }
        }
        factory.onUnbind { [weak self] listItem in
            self?.boundListItems[listItem.opaquePointer] = nil
            // Unbound for good — its row left the model — so a focused
            // row must not stay the window's focus (see releaseWindowFocus).
            listItem.child?.releaseWindowFocus()
            listItem.child = nil
        }

        let selection = NoSelection(model: store)
        let listView = ListView(model: selection, factory: factory)
        listView.showSeparators = false
        listView.singleClickActivate = false
        listView.hexpand = true
        listView.vexpand = true

        virtualizedStore = store
        virtualizedSelection = selection
        virtualizedFactory = factory
        virtualizedListView = listView
        rootScroll.child?.releaseWindowFocus()
        rootScroll.child = listView
    }

    private func makeCustomTextDocument(rows: [PreviewRow]) -> Label {
        let label = makeMarkupLabel(customTextMarkup(for: rows))
        label.addCSSClass("preview-paragraph-label")
        label.selectable = true
        label.hexpand = true
        label.halign = .fill
        customTextLabel = label
        return label
    }

    private func updateCustomTextDocument(rows: [PreviewRow]) {
        guard let label = customTextLabel else {
            clear()
            let label = makeCustomTextDocument(rows: rows)
            container.append(label)
            installMath(in: label, spans: rows.flatMap(\.mathSpans))
            return
        }
        label.markup = customTextMarkup(for: rows)
        PreviewMath.install(on: label, spans: rows.flatMap(\.mathSpans))
    }

    private func updateVirtualizedRows(to newRows: [PreviewRow]) {
        guard let store = virtualizedStore else {
            renderVirtualized(rows: newRows)
            return
        }

        let diff = RowDiff.between(old: renderedRows, new: newRows)
        guard diff.hasChanges else { return }

        virtualizedRows = newRows
        for index in diff.oldChangedRange.reversed() {
            store.remove(at: index)
        }
        for index in diff.newChangedRange {
            store.insertPlaceholder(at: index)
        }
    }

    private func updateNonVirtualizedRows(to newRows: [PreviewRow]) {
        let diff = RowDiff.between(old: renderedRows, new: newRows)
        guard diff.hasChanges else { return }

        let existingChildren = container.children()
        if diff.oldChangedRange.count == diff.newChangedRange.count,
           updateNonVirtualizedRowsInPlace(
               existingChildren: existingChildren,
               oldRows: Array(renderedRows[diff.oldChangedRange]),
               newRows: Array(newRows[diff.newChangedRange]),
               startingAt: diff.oldChangedRange.lowerBound,
           )
        {
            return
        }

        for index in diff.oldChangedRange.reversed() {
            let child = existingChildren[index]
            // The search overlay must not reach the labels about to be
            // freed (a later re-apply — zoom, a font change — would).
            forgetHighlightedLabels(under: child)
            child.releaseWindowFocus()
            child.visible = false
            container.remove(child)
        }
        if !diff.oldChangedRange.isEmpty {
            // As in clear(): the matches were for the old rows; the next
            // apply from the search controller starts afresh.
            lastAppliedMatches = []
            lastAppliedActiveIndex = nil
            lastAppliedNonEmpty = false
        }

        let retainedChildren = container.children()
        var sibling: Widget?
        if diff.prefixCount > 0 {
            sibling = retainedChildren[diff.prefixCount - 1]
        }

        for row in newRows[diff.newChangedRange] {
            let widget = makeWidget(for: row)
            container.insertChildAfter(widget, sibling: sibling)
            installMath(in: widget, for: row)
            sibling = widget
        }
        if newRows[diff.newChangedRange].contains(where: { !$0.mathSpans.isEmpty }) {
            scheduleMathFontRefresh()
        }
    }

    private func updateNonVirtualizedRowsInPlace(
        existingChildren: [Widget],
        oldRows: [PreviewRow],
        newRows: [PreviewRow],
        startingAt startIndex: Int,
    ) -> Bool {
        guard oldRows.count == newRows.count else { return false }
        for offset in oldRows.indices {
            let widget = existingChildren[startIndex + offset]
            guard updateWidgetInPlace(widget, from: oldRows[offset], to: newRows[offset]) else {
                return false
            }
            // The label keeps the highlights of its old text. The matches can
            // look the same after an edit, as they count from their own block,
            // so the next apply must not take them for painted.
            lastAppliedMatches = []
            lastAppliedActiveIndex = nil
            lastAppliedNonEmpty = false
            // The new markup may carry formulas (or drop them); the old
            // shapes point at stale offsets either way.
            if !newRows[offset].mathSpans.isEmpty || !oldRows[offset].mathSpans.isEmpty {
                installMath(in: widget, spans: newRows[offset].mathSpans)
                // A heading whose level changed gets its new font only on
                // GTK's next style pass; check the formula sizes then.
                scheduleMathFontRefresh()
            }
        }
        return true
    }

    private func updateWidgetInPlace(_ widget: Widget, from oldRow: PreviewRow, to newRow: PreviewRow) -> Bool {
        switch (oldRow, newRow) {
        case let (.heading(_, _), .heading(level, text)):
            guard let label = widget.tryCast(Label.self) else { return false }
            configureHeadingLabel(label, level: level, text: text)
            return true
        case let (.paragraphRun(_), .paragraphRun(texts)):
            guard let label = widget.tryCast(Label.self) else { return false }
            configureParagraphLabel(label, texts: texts)
            return true
        case let (.richTextRun(_), .richTextRun(segments)):
            guard let label = widget.tryCast(Label.self) else { return false }
            label.markup = richTextRunMarkup(segments)
            return true
        case let (.list(oldItems), .list(newItems)):
            // Phase B.2: any non-task list (depth-0 or nested) now
            // uses a single Label. If both renders agree on that
            // shape we can swap the markup in place; otherwise the
            // row shape changed (e.g. user added a checkbox → task
            // list) and the caller has to rebuild.
            let oldNonTask = oldItems.allSatisfy { $0.taskIndex == nil }
            let newNonTask = newItems.allSatisfy { $0.taskIndex == nil }
            guard oldNonTask, newNonTask else { return false }
            guard let label = widget.tryCast(Label.self) else { return false }
            label.markup = flatListMarkup(newItems)
            return true
        case let (.blockquoteRun(_), .blockquoteRun(texts)):
            guard let row = widget.tryCast(Box.self) else { return false }
            return configureBlockquoteRow(row, texts: texts)
        case (.thematicBreak, .thematicBreak):
            return true
        default:
            return false
        }
    }

    private func makeVirtualizedRowWidget(for row: PreviewRow, isFirst: Bool, isLast: Bool) -> Widget {
        let wrapper = Box(orientation: .vertical, spacing: 0)
        wrapper.hexpand = true
        wrapper.halign = .fill
        wrapper.marginStart = 20
        wrapper.marginEnd = 20
        wrapper.marginTop = isFirst ? 20 : 0
        wrapper.marginBottom = isLast ? 20 : 20
        wrapper.append(makeWidget(for: row))
        return wrapper
    }

    private func makeTextRun(from blocks: [RenderedBlock], startingAt index: inout Int) -> PreviewRow? {
        switch blocks[index] {
        case let .paragraph(text):
            var texts = [text]
            index += 1
            // Text with formulas keeps a label of its own.
            while PreviewMath.mayShareLabel(text), index < blocks.count {
                guard case let .paragraph(nextText) = blocks[index], PreviewMath.mayShareLabel(nextText) else { break }
                texts.append(nextText)
                index += 1
            }
            return .paragraphRun(texts)
        case let .blockquote(text):
            var texts = [text]
            index += 1
            while PreviewMath.mayShareLabel(text), index < blocks.count {
                guard case let .blockquote(nextText) = blocks[index], PreviewMath.mayShareLabel(nextText) else { break }
                texts.append(nextText)
                index += 1
            }
            return .blockquoteRun(texts)
        default:
            return nil
        }
    }

    private func makeRow(for block: RenderedBlock) -> PreviewRow {
        switch block {
        case let .heading(level, text):
            .heading(level: level, text: text)
        case let .paragraph(text):
            .paragraphRun([text])
        case let .math(tex):
            .math(tex: tex)
        case let .codeBlock(code, language):
            .codeBlock(code: code, language: language)
        case let .blockquote(text):
            .blockquoteRun([text])
        case .listItem:
            .list(items: [])
        case .thematicBreak:
            .thematicBreak
        case let .table(headers, rows, alignments):
            .table(headers: headers, rows: rows, alignments: alignments)
        case let .image(alt, source, title, style):
            .image(alt: alt, source: source, title: title, style: style)
        case let .imageGroup(items, style):
            .imageGroup(items: items, style: style)
        }
    }

    private func makeWidget(for row: PreviewRow) -> Widget {
        switch row {
        case let .heading(level, text):
            makeHeading(level: level, text: text)
        case let .paragraphRun(texts):
            makeParagraphRun(texts)
        case let .richTextRun(segments):
            makeRichTextRun(segments)
        case let .codeBlock(code, language):
            makeCodeBlock(code: code, language: language)
        case let .blockquoteRun(texts):
            makeBlockquoteRun(texts)
        case let .list(items):
            makeList(items)
        case .thematicBreak:
            makeSeparator()
        case let .table(headers, rows, alignments):
            makeTable(headers: headers, rows: rows, alignments: alignments)
        case let .image(alt, source, title, style):
            makeImageBlock(alt: alt, source: source, title: title, style: style)
        case let .imageGroup(items, style):
            makeImageGroup(items, style: style)
        case let .math(tex):
            makeMathBlock(tex: tex)
        }
    }

    /// A display formula: one centred label holding a single formula marker,
    /// in a horizontal scroller so a formula wider than the preview scrolls
    /// instead of widening the page.
    private func makeMathBlock(tex: String) -> Widget {
        let label = makeMarkupLabel(String(MathSpanExtractor.formulaMarker))
        label.selectable = true
        label.wrap = false
        label.xalign = 0.5
        label.halign = .center
        label.addCSSClass("preview-math-label")
        PreviewMath.markAsDisplayBlock(label)
        let scroller = ScrolledWindow()
        scroller.setPolicy(horizontal: GTK_POLICY_AUTOMATIC, vertical: GTK_POLICY_NEVER)
        scroller.propagateNaturalHeight = true
        scroller.hexpand = true
        scroller.addCSSClass("preview-math-block")
        scroller.child = label
        return scroller
    }

    /// Draws the formulas of a freshly built or updated row. Must run once
    /// the widget is in the preview, so its labels see the preview's font.
    private func installMath(in widget: Widget, for row: PreviewRow) {
        let spans = row.mathSpans
        guard !spans.isEmpty else { return }
        installMath(in: widget, spans: spans)
    }

    /// Hands each label under `widget` its share of `spans`, in tree order
    /// (which is markup order for every row type).
    private func installMath(in widget: Widget, spans: [MathSpan]) {
        var remaining = spans[...]
        func visit(_ widget: Widget) {
            if let label = widget.tryCast(Label.self) {
                let markers = label.markup.unicodeScalars.reduce(0) {
                    $0 + ($1 == MathSpanExtractor.formulaMarker ? 1 : 0)
                }
                guard markers > 0 else {
                    // An edit may have removed the label's formulas; drop
                    // the shapes that pointed at them.
                    PreviewMath.install(on: label, spans: [])
                    return
                }
                guard markers <= remaining.count,
                      PreviewMath.install(on: label, spans: Array(remaining.prefix(markers)))
                else {
                    // Out of step with the row's formulas: hand none of the
                    // rest to later labels, which would draw the wrong ones.
                    remaining = []
                    return
                }
                remaining = remaining.dropFirst(markers)
                return
            }
            for child in widget.children() {
                visit(child)
            }
        }
        visit(widget)
    }

    private func clear() {
        // Every row goes: one the user clicked into must not stay the
        // window's focus (see releaseWindowFocus).
        rootScroll.child?.releaseWindowFocus()
        rowsGeneration += 1
        for player in animatedImagePlayers {
            player.stop()
        }
        animatedImagePlayers.removeAll()
        renderedRows.removeAll()
        renderedBaseDirectory = nil
        renderMode = .stacked
        virtualizedRows.removeAll()
        virtualizedFactory = nil
        virtualizedSelection = nil
        virtualizedStore = nil
        virtualizedListView = nil
        boundListItems.removeAll()
        matchScrollGeneration += 1
        customTextLabel = nil
        // NOTE: blockTextSpans + codeBlockBuffers are NOT reset
        // here — `makeRows` runs before `clear()` in `render()`
        // and rewrites the spans for the new blocks. Wiping them
        // here would leave the post-render walk with no spans to
        // attach Label pointers to. They're reset at the top of
        // `makeRows` instead.
        //
        // The highlight tracking sets DO need resetting here: the
        // labels they reference are about to be removed below, so
        // a later clear/apply would dereference freed pointers.
        // The next applySearchHighlights from the controller will
        // re-populate against the rebuilt widget tree. The
        // memoization key is reset too so an "identical" call
        // against the new tree doesn't get short-circuited as
        // "same as last".
        highlightedLabelPointers = []
        highlightedCodeBlockBuffers = [:]
        lastAppliedMatches = []
        lastAppliedActiveIndex = nil
        lastAppliedNonEmpty = false
        if rootScroll.child?.widgetPointer != container.widgetPointer {
            rootScroll.child = container
        }
        for child in container.children() {
            child.visible = false
            container.remove(child)
        }
    }

    private func makeHeading(level: Int, text: RenderedText) -> Label {
        let label = makeMarkupLabel(text.markup)
        configureHeadingLabel(label, level: level, text: text)
        return label
    }

    private func makeParagraph(text: RenderedText) -> Label {
        makeParagraphRun([text])
    }

    private func makeParagraphRun(_ texts: [RenderedText]) -> Label {
        let label = makeMarkupLabel(joinedMarkup(for: texts))
        configureParagraphLabel(label, texts: texts)
        return label
    }

    /// Phase B.1: render a heading + its trailing paragraphs as a
    /// single Label whose markup mixes a heading-styled span and the
    /// body paragraph spans. Cuts a heading-with-body pair from 2
    /// widgets down to 1 — the render walk has fewer
    /// `gtk_widget_snapshot_child` recursions per frame and the
    /// Pango layout is a single object instead of two.
    ///
    /// Heading is always the first segment (by construction in
    /// `makeRows`), so its Y aligns with the row's top and the
    /// outline scroll-spy continues to land precisely on the
    /// heading line.
    private func makeRichTextRun(_ segments: [RichTextSegment]) -> Label {
        let label = makeMarkupLabel(richTextRunMarkup(segments))
        // Reuse the paragraph styling baseline (selectable text,
        // preview-paragraph-label class). The heading span carries
        // its size/weight inline via Pango markup, not via a CSS
        // class — applying `.title1`/`.title2` to the whole Label
        // would also scale the paragraph body, which we don't want.
        if !label.hasCSSClass("preview-paragraph-label") {
            label.addCSSClass("preview-paragraph-label")
        }
        if !label.hasCSSClass("preview-rich-text-run") {
            label.addCSSClass("preview-rich-text-run")
        }
        label.selectable = true
        return label
    }

    /// Markup string used by both the stacked Label and the
    /// custom-text-layout path. Heading sizes mirror the symbolic
    /// Pango sizes the legacy customTextMarkup uses for `.heading`
    /// rows, so behaviour matches the pre-B.1 customText output
    /// when this run reaches that mode.
    private func richTextRunMarkup(_ segments: [RichTextSegment]) -> String {
        var parts: [String] = []
        parts.reserveCapacity(segments.count)
        for segment in segments {
            switch segment {
            case let .heading(level, text):
                let size: String = switch level {
                case 1: "xx-large"
                case 2: "x-large"
                default: "large"
                }
                parts.append("<span weight=\"bold\" size=\"\(size)\">\(text.markup)</span>")
            case let .paragraph(text):
                parts.append(text.markup)
            }
        }
        // Double newline between segments matches the visual gap
        // between separate `heading` + `paragraphRun` widgets that the
        // pre-B.1 render produced (each Label had its own margin).
        return parts.joined(separator: "\n\n")
    }

    private func makeCodeBlock(code: String, language: String?) -> Widget {
        let inner = Box(orientation: .vertical, spacing: 10)
        inner.setMargins(14)
        inner.hexpand = true
        inner.halign = .fill

        if let language, !language.isEmpty {
            let badge = Label(language.uppercased())
            badge.addCSSClass(Self.repaintBoxCSSClass)
            badge.addCSSClass(.dimLabel)
            badge.addCSSClass("monospace")
            badge.xalign = 0
            inner.append(badge)
        }

        let buffer = Self.makeSourceBuffer(for: code, language: language)
        let view = SourceView(buffer: buffer)
        // Code reads left-to-right whatever language the interface is in:
        // mirroring a fenced block would right-align it and reorder its
        // punctuation runs.
        view.forceLeftToRight()
        view.editable = false
        view.cursorVisible = false
        view.isFocusable = false
        view.monospace = true
        view.wrapMode = .none
        view.leftMargin = 0
        view.rightMargin = 0
        view.topMargin = 0
        view.bottomMargin = 0
        view.addCSSClass("preview-code-sourceview")

        let scroll = ScrolledWindow(child: view)
        scroll.setPolicy(horizontal: .automatic, vertical: .never)
        scroll.propagateNaturalHeight = true
        scroll.propagateNaturalWidth = false
        scroll.hexpand = true
        scroll.halign = .fill
        scroll.addCSSClass("preview-code-scroll")
        inner.append(scroll)

        let overlay = Overlay()
        overlay.addCSSClass("card")
        overlay.addCSSClass("preview-code-block")
        overlay.hexpand = true
        overlay.halign = .fill
        overlay.overflow = .hidden
        overlay.child = inner
        let copyButton = makeCopyButton(label: "Copy code to clipboard".localized) { code }
        copyButton.addCSSClass("preview-code-copy")
        copyButton.marginTop = 8
        copyButton.marginEnd = 8
        overlay.addOverlay(copyButton)
        return overlay
    }

    /// Builds a ``SourceBuffer`` primed with the code block's text and the
    /// right language for syntax highlighting. Unknown / absent languages
    /// fall back to a language-less buffer so the caller still renders as
    /// plain monospace with a consistent style scheme.
    private static func makeSourceBuffer(for code: String, language: String?) -> SourceBuffer {
        let buffer: SourceBuffer
        if let rawID = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawID.isEmpty,
           let normalised = sourceLanguageAlias(for: rawID),
           let lang = SourceLanguages.manager.language(id: normalised)
        {
            buffer = SourceBuffer(language: lang)
            buffer.highlightSyntax = true
        } else {
            buffer = SourceBuffer()
            buffer.highlightSyntax = false
        }
        buffer.text = code
        buffer.styleScheme = SourceStyleSchemeManager.default.preferredScheme(dark: StyleManager.default.dark)
        return buffer
    }

    /// Maps common markdown fence info-strings onto GtkSourceView language
    /// ids. The manager already accepts the canonical ids verbatim, so this
    /// only needs to cover aliases users are used to typing. Anything not
    /// listed is passed through unchanged — the subsequent
    /// ``SourceLanguageManager/language(id:)`` lookup decides whether it
    /// matches a shipped .lang file or falls back to language-less mode.
    ///
    /// `js`/`jsx` intentionally route to `typescript` because GtkSourceView
    /// 5.18 dropped the standalone `javascript` language id in favour of
    /// the TypeScript grammar (TS is a superset of JS and parses plain JS
    /// files without issue).
    private static func sourceLanguageAlias(for rawID: String) -> String? {
        switch rawID {
        case "js", "jsx", "ts", "tsx": "typescript"
        case "py": "python"
        case "rb": "ruby"
        // `sh` is GtkSourceView's shell-script grammar — it covers bash,
        // dash, zsh, and POSIX sh. There is no separate `bash.lang` in
        // upstream GtkSourceView, so `bash` (an extremely common fence
        // info-string) has to alias here or it falls through to a raw
        // `bash` lookup that returns nil and we lose highlighting.
        case "bash", "sh", "shell", "zsh": "sh"
        case "cpp", "cxx", "c++", "hpp", "hxx": "cpp"
        // GtkSourceView ships the C# grammar under the id `c-sharp`
        // (hyphenated) — `csharp` is NOT a valid id and produces a nil
        // language lookup. Both `cs` and `csharp` need to alias to the
        // hyphenated form.
        case "cs", "csharp": "c-sharp"
        case "yml": "yaml"
        case "md": "markdown"
        case "rs": "rust"
        case "kt": "kotlin"
        case "": nil
        default: rawID
        }
    }

    private static let copyIconName = "edit-copy-symbolic"
    private static let copyConfirmedIconName = "object-select-symbolic"

    /// A copy button for the top end corner of a block's overlay. `text` is
    /// asked for only when the button is clicked.
    private func makeCopyButton(label: String, text: @escaping () -> String) -> Button {
        let button = Button(iconName: Self.copyIconName)
        button.addCSSClass("osd")
        button.addCSSClass("circular")
        button.halign = .end
        button.valign = .start
        button.tooltipText = label
        button.setAccessibleLabel(label)
        // Outer capture is strong on purpose: GTK owns the underlying
        // widget but nothing else holds the Swift Button wrapper, so a
        // weak capture here would dangle by the time the signal fires.
        // The retain breaks naturally when GTK disposes the widget —
        // that disconnects the signal and frees the ClosureBox that
        // retains the wrapper.
        //
        // The nested `task(after:)` must capture the button weakly: it
        // outlives the click handler and can fire on a timeline where
        // the widget has already been destroyed (for example when the
        // preview unmounts mid-test). A weak grab there keeps the
        // timeout a no-op instead of writing to a freed GtkButton.
        button.onClicked { [button] in
            button.clipboard.setText(text())
            button.iconName = Self.copyConfirmedIconName
            MainContext.task(after: .seconds(1)) { [weak button] in
                button?.iconName = Self.copyIconName
            }
        }
        return button
    }

    private func makeBlockquote(text: RenderedText) -> Widget {
        makeBlockquoteRun([text])
    }

    private func makeBlockquoteRun(_ texts: [RenderedText]) -> Widget {
        let row = Box(orientation: .horizontal, spacing: 12)
        row.marginStart = 4
        row.marginEnd = 4

        let accent = Separator(orientation: .vertical)
        accent.marginTop = 2
        accent.marginBottom = 2

        let label = makeMarkupLabel(joinedMarkup(for: texts))
        configureBlockquoteLabel(label, texts: texts)

        row.append(accent)
        row.append(label)
        return row
    }

    private func configureHeadingLabel(_ label: Label, level: Int, text: RenderedText) {
        label.markup = text.markup
        label.removeCSSClass(.title1)
        label.removeCSSClass(.title2)
        label.removeCSSClass(.title3)
        label.setMargins(0)
        switch level {
        case 1:
            label.addCSSClass(.title1)
            label.marginBottom = 2
        case 2:
            label.addCSSClass(.title2)
        default:
            label.addCSSClass(.title3)
        }
    }

    private func configureParagraphLabel(_ label: Label, texts: [RenderedText]) {
        label.markup = joinedMarkup(for: texts)
        if !label.hasCSSClass("preview-paragraph-label") {
            label.addCSSClass("preview-paragraph-label")
        }
        label.selectable = true
    }

    private func configureBlockquoteLabel(_ label: Label, texts: [RenderedText]) {
        label.markup = joinedMarkup(for: texts)
        if !label.hasCSSClass("preview-blockquote-label") {
            label.addCSSClass("preview-blockquote-label")
        }
        if !label.hasCSSClass(.dimLabel) {
            label.addCSSClass(.dimLabel)
        }
        label.selectable = true
        label.hexpand = true
        label.halign = .fill
    }

    private func configureBlockquoteRow(_ row: Box, texts: [RenderedText]) -> Bool {
        guard let label = row.children().last?.tryCast(Label.self) else { return false }
        configureBlockquoteLabel(label, texts: texts)
        return true
    }

    private static let customTextRule = "────────────────"

    private func customTextMarkup(for rows: [PreviewRow]) -> String {
        rows.enumerated().map { index, row in
            customTextMarkup(for: row, isLast: index == rows.count - 1)
        }.joined()
    }

    private func customTextMarkup(for row: PreviewRow, isLast: Bool) -> String {
        let separator = isLast ? "" : "\n\n"
        switch row {
        case let .heading(level, text):
            let size: String
            switch level {
            case 1:
                size = "xx-large"
            case 2:
                size = "x-large"
            default:
                size = "large"
            }
            return "<span weight=\"bold\" size=\"\(size)\">\(text.markup)</span>\(separator)"
        case let .paragraphRun(texts):
            return joinedMarkup(for: texts) + separator
        case let .richTextRun(segments):
            return richTextRunMarkup(segments) + separator
        case let .blockquoteRun(texts):
            let quoteMarkup = texts.map { "<span alpha=\"70%\">│ \($0.markup)</span>" }
                .joined(separator: "\n\n")
            return quoteMarkup + separator
        case let .list(items):
            return customTextMarkup(forListItems: items) + separator
        case .thematicBreak:
            return "<span alpha=\"45%\">\(Self.customTextRule)</span>\(separator)"
        case .codeBlock, .table, .image, .imageGroup, .math:
            return separator
        }
    }

    private func customTextMarkup(forListItems items: [ListPreviewItem]) -> String {
        var lines: [String] = []
        for (index, item) in items.enumerated() {
            let indentation = String(repeating: "\u{00A0}\u{00A0}", count: item.depth)
            let line = "\(indentation)\(displayMarker(for: item.marker, depth: item.depth)) \(item.text.markup)"
            if item.loose, index > 0 {
                lines.append("")
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private func joinedMarkup(for texts: [RenderedText]) -> String {
        texts.map(\.markup).joined(separator: "\n\n")
    }

    private func makeList(_ items: [(text: RenderedText, depth: Int, marker: String, loose: Bool, taskIndex: Int?)]) -> Widget {
        // Phase B.2 (extended): any list with no checkbox marker
        // collapses to a single Label, regardless of depth. Indent
        // per nesting level is approximated through leading spaces
        // in the Pango markup. Task lists still need per-row
        // widgets because checkbox markers are interactive.
        if items.allSatisfy({ $0.taskIndex == nil }) {
            return makeFlatListAsLabel(items)
        }

        if items.allSatisfy({ $0.depth == 0 }) {
            return makeFlatList(items)
        }

        let list = Box(orientation: .vertical, spacing: 0)
        for item in items {
            list.append(makeListItem(
                text: item.text,
                depth: item.depth,
                marker: item.marker,
                compact: !isTaskListMarker(item.marker),
                loose: item.loose,
                taskIndex: item.taskIndex,
            ))
        }
        return list
    }

    /// Markup string for a non-task list (any depth). Shared between
    /// the initial-build path (``makeFlatListAsLabel``) and the
    /// in-place update path (``updateWidgetInPlace``), so a typing-
    /// debounced refresh that only changed one bullet can keep the
    /// Label widget alive and just swap its `markup`.
    ///
    /// Indent per nesting level is rendered through leading spaces
    /// (Pango Label has no per-line `indent` knob exposed through
    /// swift-adwaita yet — see Phase B.2 trade-off comment in
    /// `makeFlatListAsLabel`). Two spaces per depth level approximates
    /// the 10 px / level the per-row Box layout uses; visually close
    /// for short bullets, slightly tighter for deep nesting.
    private func flatListMarkup(_ items: [(text: RenderedText, depth: Int, marker: String, loose: Bool, taskIndex: Int?)]) -> String {
        let markers = items.map { displayMarker(for: $0.marker, depth: $0.depth) }
        let maxMarkerWidth = markers.map(\.count).max() ?? 1
        let padTarget = maxMarkerWidth + 2
        var lines: [String] = []
        lines.reserveCapacity(items.count)
        for (index, item) in items.enumerated() {
            let marker = markers[index]
            let padCount = max(padTarget - marker.count, 1)
            let pad = String(repeating: " ", count: padCount)
            let depthIndent = item.depth > 0 ? String(repeating: "  ", count: item.depth) : ""
            lines.append("\(depthIndent)<span alpha=\"60%\">\(marker)</span>\(pad)\(item.text.markup)")
        }
        let separator = items.contains(where: \.loose) ? "\n\n" : "\n"
        return lines.joined(separator: separator)
    }

    /// Phase B.2 single-Label path for a flat list of non-task items.
    /// Cuts a 4-bullet list from `Grid + 8 Labels` (9 widgets) down to
    /// one Label — that's the per-frame snapshot of a third of the
    /// showcase's preview-pane widget count.
    ///
    /// Visual fidelity trade-off: long bullets that wrap onto a
    /// second line don't get a hanging indent (the wrapped text
    /// starts back at column 0 because Pango Label doesn't expose
    /// `pango_layout_set_indent` through swift-adwaita yet). Markers
    /// stay aligned per-list via fixed-width padding computed off
    /// the widest marker in the list — visually identical to the
    /// Grid layout for the common case of single-line items.
    private func makeFlatListAsLabel(_ items: [(text: RenderedText, depth: Int, marker: String, loose: Bool, taskIndex: Int?)]) -> Widget {
        let label = makeMarkupLabel(flatListMarkup(items))
        label.selectable = true
        label.hexpand = true
        label.halign = .fill
        label.xalign = 0
        if !label.hasCSSClass("preview-flat-list-label") {
            label.addCSSClass("preview-flat-list-label")
        }
        return label
    }

    private func makeFlatList(_ items: [(text: RenderedText, depth: Int, marker: String, loose: Bool, taskIndex: Int?)]) -> Widget {
        let grid = Grid(columnSpacing: PreviewMetrics.listMarkerSpacing, rowSpacing: 0)
        grid.hexpand = true
        grid.halign = .fill
        grid.valign = .start

        for (rowIndex, item) in items.enumerated() {
            let compact = !isTaskListMarker(item.marker)
            let cells = makeListItemCells(
                text: item.text,
                depth: item.depth,
                marker: item.marker,
                compact: compact,
                taskIndex: item.taskIndex,
            )
            applyFlatListSpacing(markerLabel: cells.markerLabel, contentLabel: cells.contentLabel, loose: item.loose)
            grid.attach(cells.markerLabel, column: 0, row: rowIndex)
            grid.attach(cells.contentLabel, column: 1, row: rowIndex)
        }

        return grid
    }

    private func makeListItem(text: RenderedText, depth: Int, marker: String, compact: Bool, loose: Bool, taskIndex: Int?) -> Widget {
        let row = Box(orientation: .horizontal, spacing: PreviewMetrics.listMarkerSpacing)
        row.marginStart = PreviewMetrics.listIndentPerLevel * depth
        row.addCSSClass("preview-list-row")
        row.addCSSClass(compact ? "preview-compact-list-row" : "preview-task-list-row")
        if loose {
            row.addCSSClass("preview-loose-list-row")
        }
        if depth > 0 {
            row.addCSSClass("preview-nested-list-row")
        }

        let cells = makeListItemCells(text: text, depth: depth, marker: marker, compact: compact, taskIndex: taskIndex)
        row.append(cells.markerLabel)
        row.append(cells.contentLabel)

        return row
    }

    private func makeListItemCells(text: RenderedText, depth: Int, marker: String, compact: Bool, taskIndex: Int?) -> (markerLabel: Label, contentLabel: Label) {
        let markerLabel = Label(displayMarker(for: marker, depth: depth))
        markerLabel.addCSSClass(Self.repaintBoxCSSClass)
        markerLabel.xalign = 0
        markerLabel.yalign = 0
        markerLabel.valign = .start
        markerLabel.addCSSClass(.dimLabel)
        markerLabel.addCSSClass(compact ? "preview-compact-list-marker" : "preview-task-list-marker")
        markerLabel.widthChars = markerWidth(for: marker)

        let contentLabel = makeMarkupLabel(text.markup)
        contentLabel.selectable = true
        contentLabel.hexpand = true
        contentLabel.halign = .fill
        contentLabel.yalign = 0
        contentLabel.valign = .start
        contentLabel.addCSSClass(compact ? "preview-compact-list-label" : "preview-task-list-label")
        contentLabel.setMargins(0)

        if let taskIndex {
            markerLabel.addCSSClass("preview-task-checkbox")
            markerLabel.setCursor(name: "pointer")
            let click = GestureClick()
            click.onReleased { [weak self] _, _, _ in
                self?.taskCheckboxToggleHandler?(taskIndex)
            }
            markerLabel.addController(click)
        }

        return (markerLabel, contentLabel)
    }

    private func applyFlatListSpacing(markerLabel: Label, contentLabel: Label, loose: Bool) {
        let topMargin = loose ? 18 : 2
        markerLabel.marginTop = topMargin
        markerLabel.marginBottom = 2
        contentLabel.marginTop = topMargin
        contentLabel.marginBottom = 2
    }

    /// Invoked when the user clicks the `☐` / `☑` glyph in front of a
    /// task list item. The `Int` is the 0-based document-order index
    /// stamped on `RenderedBlock.listItem.taskIndex`. The receiver is
    /// expected to hand it off to `TaskListToggle.toggle(in:atTaskIndex:)`,
    /// persist the rewritten markdown, and re-render the preview.
    var taskCheckboxToggleHandler: ((Int) -> Void)?

    /// Called with the new zoom percent when a Ctrl+scroll gesture over this
    /// preview zoomed. The owner persists it through the normal settings
    /// path, which fans the new typography back out to every preview.
    var previewZoomChangeHandler: ((Int) -> Void)?

    /// The typography step classes currently on the root; ``applyTypography``
    /// removes them before adding the new step's, so the root always carries
    /// exactly one zoom and one line-spacing class.
    private var appliedTypography: (zoom: String, spacing: String)?
    private var mathFontRefreshScheduled = false
    private var postponedMathPassScheduled = false
    private var currentBindParseDeadline: ContinuousClock.Instant?
    private var mathFontRefreshTicks = 0

    /// The zoom this preview is currently rendered at. Updated by
    /// ``applyTypography``, which the Ctrl+scroll path needs to take its
    /// next step from.
    private(set) var previewZoomPercent = AppSettings.defaultPreviewZoomPercent

    /// Runs one Ctrl+scroll zoom step over this preview, exactly like the
    /// scroll controller's handler does. Returns true when the gesture was
    /// consumed as a zoom (the event must not scroll the view). With no
    /// ``previewZoomChangeHandler`` installed there is nobody to handle the
    /// gesture, so false is returned and the event scrolls as usual — a
    /// preview never swallows input it does not act on.
    @discardableResult
    func handlePreviewZoomScroll(deltaY: Double, modifiers: UInt32) -> Bool {
        guard previewZoomChangeHandler != nil else { return false }
        guard let newZoom = PreviewTypography.zoomAfterScroll(
            current: previewZoomPercent,
            deltaY: deltaY,
            modifiers: modifiers,
        ) else {
            return false
        }
        previewZoomChangeHandler?(newZoom)
        return true
    }

    /// Applies the app-wide preview typography to this preview by swapping
    /// the `preview-zoom-*` / `preview-spacing-*` CSS classes on the root
    /// for the step the preferences select. The static stylesheet (see
    /// ``PreviewTypography/installGlobalStylesheet()``) carries one rule
    /// per step, so restyling is a plain GTK class swap: GTK invalidates
    /// the preview's CSS subtree and the next frame re-resolves every
    /// already-rendered label, code view and table at the new sizes. No
    /// provider reload, no markdown re-render — and the code views keep
    /// their scroll positions.
    func applyTypography(zoomPercent: Int, lineSpacingPercent: Int) {
        let previousZoomPercent = previewZoomPercent
        previewZoomPercent = PreviewTypography.snappedZoomPercent(zoomPercent)
        let classes = PreviewTypography.cssClasses(
            zoomPercent: zoomPercent,
            lineSpacingPercent: lineSpacingPercent,
        )
        if let applied = appliedTypography {
            rootScroll.removeCSSClass(applied.zoom)
            rootScroll.removeCSSClass(applied.spacing)
        }
        rootScroll.addCSSClass(classes.zoom)
        rootScroll.addCSSClass(classes.spacing)
        appliedTypography = classes
        rootScroll.queueResize()
        // Formulas are laid out at a pixel size, so a zoom step lays them
        // out again at once (the text follows when GTK restyles on the next
        // frame), then checks against the restyled fonts.
        if previewZoomPercent != previousZoomPercent {
            MathRenderer.withParseBudget(MathParseBudgets.zoomStep) {
                PreviewMath.rescale(
                    under: rootScroll.child ?? container,
                    by: Double(previewZoomPercent) / Double(previousZoomPercent)
                )
            }
            schedulePostponedMathPass()
            reapplySearchHighlights()
        }
        scheduleMathFontRefresh()
    }

    /// Re-lays out formulas whose labels' fonts changed — the zoom step after
    /// GTK restyles, or the desktop's font settings — checking for a few
    /// frames, since GTK applies a new font during a frame's style pass.
    func scheduleMathFontRefresh() {
        // A note without formulas has none to refresh: walking its whole
        // preview each frame of a resize would be for nothing.
        guard rendersMath else { return }
        mathFontRefreshTicks = 0
        guard !mathFontRefreshScheduled else { return }
        mathFontRefreshScheduled = true
        rootScroll.addTickCallback { [weak self] in
            guard let self else { return false }
            mathFontRefreshTicks += 1
            let refreshed = MathRenderer.withParseBudget(MathParseBudgets.followUpFrame) {
                PreviewMath.refreshFontSizes(under: rootScroll.child ?? container)
            }
            if refreshed {
                schedulePostponedMathPass()
                reapplySearchHighlights()
            }
            guard mathFontRefreshTicks > 10 else { return true }
            mathFontRefreshScheduled = false
            return false
        }
    }

    /// Laying formulas out again replaces their labels' attributes, which
    /// carry the search highlights too; put the current ones back.
    private func reapplySearchHighlights() {
        guard lastAppliedNonEmpty else { return }
        let matches = lastAppliedMatches
        let activeIndex = lastAppliedActiveIndex
        lastAppliedMatches = []
        lastAppliedNonEmpty = false
        applySearchHighlights(matches: matches, activeIndex: activeIndex)
    }

    private func displayMarker(for marker: String, depth: Int) -> String {
        switch marker {
        case "[x]":
            "☑"
        case "[ ]":
            "☐"
        case "-":
            depth == 0 ? "•" : "◦"
        default:
            marker
        }
    }

    private func isTaskListMarker(_ marker: String) -> Bool {
        marker == "[x]" || marker == "[ ]"
    }

    private func markerWidth(for marker: String) -> Int {
        switch marker {
        case "-":
            1
        case "[x]", "[ ]":
            2
        default:
            max(marker.count, 2)
        }
    }

    private func makeSeparator() -> Separator {
        let separator = Separator()
        separator.marginTop = 6
        separator.marginBottom = 6
        return separator
    }

    /// Readable minimum column width (in average characters) for wrapping
    /// table cells. Short columns keep their own character length so they
    /// stay compact; long prose columns clamp to this floor so GTK4's
    /// `GTK_SCROLL_MINIMUM` viewport wraps them within the pane when few
    /// columns are present and falls back to horizontal scrolling when many
    /// columns would otherwise be crushed unreadable.
    static let tableColumnReadableMinChars = 14

    /// The longest word a table cell keeps whole. Longer ones — URLs, hashes —
    /// break anywhere instead of forcing their column wide.
    static let tableWordMaxChars = 24

    static func hasOverlongTableWord(_ text: String) -> Bool {
        text.split(whereSeparator: \.isWhitespace).contains { $0.count > tableWordMaxChars }
    }

    /// A table as tab-separated plain text, one line per row, which
    /// spreadsheets paste as cells. Holds the cells the preview shows: short
    /// rows are padded and cells beyond the header's columns are left out.
    static func tableClipboardText(headers: [RenderedText], rows: [[RenderedText]]) -> String {
        ([headers] + rows).map { row in
            headers.indices.map { column in
                guard column < row.count else { return "" }
                return row[column].plainText
                    .split { $0 == "\t" || $0.isNewline }
                    .joined(separator: " ")
            }.joined(separator: "\t")
        }.joined(separator: "\n")
    }

    /// Computes each column's `widthChars` floor from the table's header and
    /// body cells.
    static func tableColumnMinChars(
        headers: [RenderedText],
        rows: [[RenderedText]],
    ) -> [Int] {
        let columnCount = headers.count
        guard columnCount > 0 else { return [] }
        var maxChars = Array(repeating: 0, count: columnCount)
        for (index, cell) in headers.enumerated() {
            maxChars[index] = max(maxChars[index], cell.plainText.count)
        }
        for row in rows {
            for (index, cell) in row.enumerated() where index < columnCount {
                maxChars[index] = max(maxChars[index], cell.plainText.count)
            }
        }
        return maxChars.map { max(1, min($0, tableColumnReadableMinChars)) }
    }

    private func makeTable(headers: [RenderedText], rows: [[RenderedText]], alignments: [RenderedTableAlignment]) -> Widget {
        let card = Overlay()
        card.addCSSClass("card")
        card.addCSSClass("preview-table-card")
        card.hexpand = true
        card.vexpand = false
        card.halign = .fill
        card.valign = .start
        card.overflow = .hidden

        let columnCount = headers.count
        guard columnCount > 0 else { return card }

        let minChars = Self.tableColumnMinChars(headers: headers, rows: rows)

        let grid = Grid(columnSpacing: 0, rowSpacing: 0)
        grid.addCSSClass("preview-table-grid")
        grid.hexpand = true
        grid.halign = .fill
        grid.valign = .start

        func makeCellLabel(
            _ cell: RenderedText,
            column: Int,
            isHeader: Bool,
            hasBottomDivider: Bool,
        ) -> Label {
            let markup = isHeader ? "<b>\(cell.markup)</b>" : cell.markup
            let label = makeMarkupLabel(markup)
            label.addCSSClass("preview-table-body")
            label.addCSSClass("preview-table-cell")
            if isHeader {
                label.addCSSClass("preview-table-header")
            } else if hasBottomDivider {
                label.addCSSClass("preview-table-row-divider")
            }
            if column == columnCount - 1 {
                label.addCSSClass("preview-table-last-column")
            }
            // Wrapping between words makes the longest word the cell's
            // minimum width, in the font it is drawn in.
            if !Self.hasOverlongTableWord(cell.plainText) {
                label.pangoWrapMode = .word
            }
            label.widthChars = minChars[column]
            label.maxWidthChars = -1
            label.halign = .fill
            label.valign = .fill
            label.yalign = 0

            let alignment: RenderedTableAlignment = column < alignments.count ? alignments[column] : .leading
            switch alignment {
            case .leading:
                label.xalign = 0
                label.justify = .left
            case .center:
                label.xalign = 0.5
                label.justify = .center
            case .trailing:
                // `---:` is the right-hand side in every interface language,
                // so the label must not mirror; the grid still does. Pango
                // swaps the sides again for the lines of right-to-left text.
                label.forceLeftToRight()
                label.xalign = 1
                label.justify = pango_find_base_dir(cell.plainText, -1) == PANGO_DIRECTION_RTL ? .left : .right
            }
            return label
        }

        for column in 0 ..< columnCount {
            let cell = makeCellLabel(
                headers[column],
                column: column,
                isHeader: true,
                hasBottomDivider: false,
            )
            grid.attach(cell, column: column, row: 0)
        }

        for (rowIndex, row) in rows.enumerated() {
            let hasBottomDivider = rowIndex + 1 < rows.count
            for column in 0 ..< columnCount {
                let text = column < row.count ? row[column] : RenderedText.plain("")
                let cell = makeCellLabel(
                    text,
                    column: column,
                    isHeader: false,
                    hasBottomDivider: hasBottomDivider,
                )
                grid.attach(cell, column: column, row: 1 + rowIndex)
            }
        }

        let scroll = ScrolledWindow(child: grid)
        scroll.setPolicy(horizontal: GTK_POLICY_AUTOMATIC, vertical: GTK_POLICY_EXTERNAL)
        scroll.propagateNaturalHeight = false
        scroll.propagateNaturalWidth = false
        scroll.kineticScrolling = false
        scroll.hexpand = true
        scroll.halign = .fill
        scroll.addCSSClass("preview-table-scroll")
        Self.leaveVerticalScrollingToThePreview(scroll)

        let content = Box(orientation: .vertical, spacing: 0)
        content.append(scroll)
        if let layout = Self.makeTableCardLayout() {
            gtk_widget_set_layout_manager(content.widgetPointer, layout)
        }
        card.child = content

        let copyButton = makeCopyButton(label: "Copy table to clipboard".localized) {
            Self.tableClipboardText(headers: headers, rows: rows)
        }
        copyButton.addCSSClass("preview-table-copy")
        copyButton.marginTop = 4
        copyButton.marginEnd = 6
        card.addOverlay(copyButton)
        return card
    }

    /// Lets the wheel scroll the note while the pointer is over a table.
    ///
    /// A scrolled window whose vertical policy is `EXTERNAL`, or whose
    /// horizontal scrollbar shows, consumes vertical scrolling even with
    /// nothing to scroll that way. Its own controllers are therefore limited
    /// to horizontal scrolling. That also hides Shift+wheel from them, since
    /// GTK reports it as vertical, so it is handled here.
    private static func leaveVerticalScrollingToThePreview(_ scroll: ScrolledWindow) {
        if let controllers = gtk_widget_observe_controllers(scroll.widgetPointer) {
            defer { g_object_unref(UnsafeMutableRawPointer(controllers)) }
            for index in 0 ..< g_list_model_get_n_items(controllers) {
                guard let controller = g_list_model_get_item(controllers, index) else { continue }
                // The widget keeps it.
                defer { g_object_unref(controller) }
                if g_type_check_instance_is_a(
                    controller.assumingMemoryBound(to: GTypeInstance.self),
                    gtk_event_controller_scroll_get_type(),
                ) != 0 {
                    gtk_event_controller_scroll_set_flags(OpaquePointer(controller), .horizontal)
                }
            }
        }

        let shiftWheel = EventControllerScroll(flags: .vertical)
        let controllerPointer = shiftWheel.opaquePointer
        let scrollPointer = scroll.opaquePointer
        shiftWheel.onScroll { _, deltaY in
            let state = gtk_event_controller_get_current_event_state(controllerPointer)
            guard state.rawValue & GDK_SHIFT_MASK.rawValue != 0,
                  let adjustment = gtk_scrolled_window_get_hadjustment(scrollPointer)
            else { return false }
            let pageSize = gtk_adjustment_get_page_size(adjustment)
            guard gtk_adjustment_get_upper(adjustment) > pageSize else { return false }
            // The steps GtkScrolledWindow uses for a wheel and for a touchpad.
            let isWheel = gtk_event_controller_scroll_get_unit(controllerPointer) == GDK_SCROLL_UNIT_WHEEL
            let step = isWheel ? pow(pageSize, 2.0 / 3.0) : 2.5
            gtk_adjustment_set_value(adjustment, gtk_adjustment_get_value(adjustment) + deltaY * step)
            return true
        }
        scroll.addController(shiftWheel)
    }

    /// Height-for-width layout manager for table cards.
    ///
    /// A `GtkScrolledWindow` with `hscrollbar-policy = AUTOMATIC` reports
    /// `GTK_SIZE_REQUEST_CONSTANT_SIZE` and measures its child vertically with
    /// `for_size = -1`, which returns the inner `GtkGrid`'s height at its
    /// narrowest column width (`tableColumnReadableMinChars`) — leaving large
    /// trailing blank space whenever the pane is wider than that minimum (and
    /// never shrinking when switching from Split view to standalone Preview).
    ///
    /// Measuring the inner `GtkGrid` vertically at `max(forSize, gridMinW)`
    /// gives the card the exact wrapped height for the current pane width while
    /// preserving horizontal scrolling when `forSize < gridMinW`.
    private static func makeTableCardLayout() -> UnsafeMutablePointer<GtkLayoutManager>? {
        gtk_custom_layout_new(
            { _ in GTK_SIZE_REQUEST_HEIGHT_FOR_WIDTH },
            { widget, orientation, forSize, minimum, natural, minimumBaseline, naturalBaseline in
                minimumBaseline?.pointee = -1
                naturalBaseline?.pointee = -1
                guard let widget, let scroll = gtk_widget_get_first_child(widget) else {
                    minimum?.pointee = 0
                    natural?.pointee = 0
                    return
                }

                if orientation == GTK_ORIENTATION_HORIZONTAL {
                    gtk_widget_measure(scroll, orientation, forSize, minimum, natural, nil, nil)
                    return
                }

                // Only the grid is measured: the scrolled window would lay
                // every cell out once more, at the narrowest width.
                let scrollOpaque = OpaquePointer(scroll)
                guard let viewport = gtk_scrolled_window_get_child(scrollOpaque),
                      let grid = gtk_widget_get_first_child(viewport)
                else {
                    minimum?.pointee = 0
                    natural?.pointee = 0
                    return
                }

                var gridMinW: gint = 0
                gtk_widget_measure(grid, GTK_ORIENTATION_HORIZONTAL, -1, &gridMinW, nil, nil, nil)

                let measureWidth: gint = forSize >= 0 ? max(forSize, gridMinW) : -1
                var gridMinH: gint = 0
                var gridNatH: gint = 0
                gtk_widget_measure(grid, GTK_ORIENTATION_VERTICAL, measureWidth, &gridMinH, &gridNatH, nil, nil)

                var scrollbarMinH: gint = 0
                var scrollbarNatH: gint = 0
                if forSize >= 0,
                   forSize < gridMinW,
                   gtk_scrolled_window_get_overlay_scrolling(scrollOpaque) == 0,
                   let hscrollbar = gtk_scrolled_window_get_hscrollbar(scrollOpaque)
                {
                    gtk_widget_measure(hscrollbar, GTK_ORIENTATION_VERTICAL, -1, &scrollbarMinH, &scrollbarNatH, nil, nil)
                }

                minimum?.pointee = gridMinH + scrollbarMinH
                natural?.pointee = gridNatH + scrollbarNatH
            },
            { widget, width, height, baseline in
                guard let widget, let scroll = gtk_widget_get_first_child(widget) else { return }
                gtk_widget_allocate(scroll, width, height, baseline, nil)
            },
        )
    }

    /// Pure per-cell searchable-offset geometry for a table block, in the
    /// exact order ``MarkdownSearchEngine/searchableText(for:)`` emits cells
    /// (all headers row-major, then each body row's real cells). Each cell
    /// records its row-major `cellIndex` in the rendered `GtkGrid`, or `nil`
    /// for extra cells in an over-long ragged row beyond `headers.count`.
    static func tableCellGeometries(
        headers: [RenderedText],
        rows: [[RenderedText]],
    ) -> [TableCellGeometry] {
        let columnCount = headers.count
        guard columnCount > 0 else { return [] }

        var cells: [TableCellGeometry] = []
        var searchableOffset = 0

        func appendCell(_ cell: RenderedText, gridRow: Int, column: Int) {
            let length = cell.plainText.count
            let cellIndex: Int? = column < columnCount ? (gridRow * columnCount + column) : nil
            cells.append(TableCellGeometry(
                searchableOffset: searchableOffset,
                length: length,
                cellIndex: cellIndex,
                labelPointer: nil,
            ))
            searchableOffset += length + 1
        }

        for column in 0 ..< headers.count {
            appendCell(headers[column], gridRow: 0, column: column)
        }
        for (rowIndex, row) in rows.enumerated() {
            for column in 0 ..< row.count {
                appendCell(row[column], gridRow: 1 + rowIndex, column: column)
            }
        }

        return cells
    }

    private func makeImageBlock(alt: String, source: String?, title: String?, style: ImageBlockStyle) -> Widget {
        switch style {
        case .card:
            return makeCardImageBlock(alt: alt, source: source, title: title)
        case .plain:
            return makePlainImageBlock(alt: alt, source: source, title: title)
        }
    }

    /// Featured-image rendering used when the markdown puts the image in
    /// its own paragraph (blank lines around it). Wraps the picture in a
    /// libadwaita `.card` with a caption underneath.
    private func makeCardImageBlock(alt: String, source: String?, title: String?) -> Widget {
        let wrapper = Box(orientation: .vertical, spacing: 10)
        wrapper.addCSSClass("card")
        wrapper.addCSSClass("preview-image-card")
        wrapper.hexpand = true

        if let image = makeBlockImageWidget(alt: alt, source: source, title: title) {
            wrapper.append(image)
        }

        let label = Label(imageDescription(alt: alt, source: source, title: title))
        label.wrap = true
        label.xalign = 0
        label.addCSSClass(.dimLabel)
        wrapper.append(label)
        return wrapper
    }

    /// Tight, in-flow rendering used when the image lives on its own line
    /// inside a mixed-content paragraph. No card chrome and no caption —
    /// the picture sits in the same column as the surrounding prose so the
    /// transition between text and image stays visually contiguous.
    private func makePlainImageBlock(alt: String, source: String?, title: String?) -> Widget {
        makeBlockImageWidget(alt: alt, source: source, title: title) ?? Box()
    }

    private func makeImageGroup(_ items: [RenderedImageItem], style _: ImageBlockStyle) -> Widget {
        // Image groups (typically badge rows) historically render without
        // any chrome regardless of how the source paragraph framed them,
        // so we accept the style flag for API symmetry but ignore it.
        let row = Box(orientation: .horizontal, spacing: PreviewMetrics.badgeSpacing)
        row.halign = .start
        row.valign = .start
        row.hexpand = false
        row.addCSSClass("preview-image-group")
        for item in items {
            row.append(makeLinkedImageWidget(item))
        }
        return row
    }

    private func makeLinkedImageWidget(_ item: RenderedImageItem) -> Widget {
        let picture = makePictureWidget(
            alt: item.alt,
            source: item.source,
            title: item.title,
            preferredHeight: PreviewMetrics.badgeImageHeight,
            expandsHorizontally: false,
        )

        if let source = item.source,
           let resolved = resolveImageSource(source)
        {
            switch resolved {
            case let .local(localURL):
                PreviewImagePaintableLoader.loadImage(
                    at: localURL,
                    into: picture,
                    preferredHeight: PreviewMetrics.badgeImageHeight,
                    constrainWidthToAspectRatio: true,
                )
            case let .remote(remoteURL):
                remoteImageLoader(remoteURL) { [weak self, picture, rowsGeneration] localURL in
                    guard let localURL, let self, self.rowsGeneration == rowsGeneration else { return }
                    PreviewImagePaintableLoader.loadImage(
                        at: localURL,
                        into: picture,
                        preferredHeight: PreviewMetrics.badgeImageHeight,
                        constrainWidthToAspectRatio: true,
                    )
                }
            }
        }

        if let link = item.linkDestination?.trimmingCharacters(in: .whitespacesAndNewlines),
           !link.isEmpty
        {
            // Wrapping the picture in a `Button` worked but inherited the
            // libadwaita min-height (~30px), which silently capped how
            // large badges could render even when the Picture itself
            // requested more. A plain Box with a `GestureClick` keeps the
            // hit target without imposing size constraints or chrome.
            let wrapper = Box(orientation: .horizontal, spacing: 0)
            wrapper.addCSSClass("preview-image-link")
            wrapper.halign = .start
            wrapper.valign = .center
            wrapper.append(picture)
            wrapper.tooltipText = item.alt.isEmpty ? link : item.alt

            let click = GestureClick()
            let openLink = URIScheme.allowlist(.http, .https, .mailto, .file) { [weak window] uri in
                UriLauncher(uri: uri).launch(parent: window)
            }
            click.onReleased { _, _, _ in openLink(link) }
            wrapper.addController(click)
            return wrapper
        }

        picture.tooltipText = item.alt.isEmpty ? item.plainText : item.alt
        return picture
    }

    private func makeBlockImageWidget(alt: String, source: String?, title: String?) -> Widget? {
        guard let source,
              let resolved = resolveImageSource(source)
        else {
            return nil
        }

        let picture = makePictureWidget(
            alt: alt,
            source: source,
            title: title,
            preferredHeight: nil,
            expandsHorizontally: true,
        )
        picture.tooltipText = imageAlternativeText(alt: alt, source: source, title: title)

        let clamp = Clamp()
        let initialWidth = resolvedBlockImageWidth()
        clamp.maximumSize = initialWidth
        clamp.tighteningThreshold = initialWidth
        clamp.hexpand = true
        clamp.halign = .fill
        clamp.child = picture
        clamp.overflow = .hidden

        switch resolved {
        case let .local(localURL):
            loadBlockImage(at: localURL, into: picture, clamp: clamp)
        case let .remote(remoteURL):
            remoteImageLoader(remoteURL) { [weak self, picture, clamp, rowsGeneration] localURL in
                guard let localURL, let self, self.rowsGeneration == rowsGeneration else { return }
                loadBlockImage(at: localURL, into: picture, clamp: clamp)
            }
        }
        return clamp
    }

    private func makePictureWidget(
        alt: String,
        source: String?,
        title: String?,
        preferredHeight: Int?,
        expandsHorizontally: Bool,
    ) -> Picture {
        let picture = Picture()
        picture.alternativeText = imageAlternativeText(alt: alt, source: source, title: title)
        // For badges (preferredHeight set) we must NOT let GTK shrink the
        // Picture below its size request — otherwise a late-arriving
        // image (remote SVG) lands after initial layout already settled
        // on a 0-width allocation and the badge ends up rendered tiny.
        picture.canShrink = preferredHeight == nil
        picture.contentFit = .contain
        picture.hexpand = expandsHorizontally
        picture.vexpand = expandsHorizontally
        picture.halign = expandsHorizontally ? .fill : .start
        picture.valign = expandsHorizontally ? .fill : .center
        if let preferredHeight {
            picture.setSizeRequest(width: -1, height: preferredHeight)
        }
        return picture
    }

    private func loadBlockImage(at localURL: URL, into picture: Picture, clamp: Clamp) {
        if isAnimatedGIF(localURL),
           PreviewImagePaintableLoader.isLoadableFile(localURL),
           PreviewImagePaintableLoader.hasReasonableDimensions(localURL, animated: true),
           let player = PreviewAnimatedImagePlayer(
               localURL: localURL,
               picture: picture,
           )
        {
            animatedImagePlayers.append(player)
            updateBlockImageSize(of: picture, clamp: clamp)
            return
        }
        PreviewImagePaintableLoader.loadImage(at: localURL, into: picture) { [weak self, picture, clamp] in
            self?.updateBlockImageSize(of: picture, clamp: clamp)
        }
    }

    private func isAnimatedGIF(_ localURL: URL) -> Bool {
        localURL.pathExtension.caseInsensitiveCompare("gif") == .orderedSame
    }

    private func updateBlockImageSize(of picture: Picture, clamp: Clamp) {
        let availableWidth = resolvedBlockImageWidth()

        let intrinsicWidth: Int
        let intrinsicHeight: Int
        // Prefer the SVG's declared width/height over Picture.intrinsicSize:
        // some GdkPixbuf / glycin SVG loaders return a square default
        // regardless of the `width` and `height` attributes in the XML,
        // which breaks aspect-ratio layout.
        let svgDims: (width: Double, height: Double)? = picture.fileURL
            .flatMap { PreviewImagePaintableLoader.svgDimensions(from: $0) }
        if let svgDims {
            intrinsicWidth = max(Int(svgDims.width.rounded()), 1)
            intrinsicHeight = max(Int(svgDims.height.rounded()), 1)
        } else if let intrinsic = picture.intrinsicSize {
            intrinsicWidth = intrinsic.width
            intrinsicHeight = intrinsic.height
        } else {
            applyClampSize(clamp, targetSize: availableWidth)
            return
        }

        let displayWidth = min(intrinsicWidth, availableWidth)
        let aspectRatio = Double(intrinsicWidth) / Double(intrinsicHeight)
        let displayHeight = max(Int((Double(displayWidth) / aspectRatio).rounded()), 1)

        let clampChanged = applyClampSize(clamp, targetSize: displayWidth)

        // For SVG wrap the picture in an AspectFrame that pins the
        // declared ratio — some GdkPixbuf / glycin SVG loaders report a
        // square intrinsic aspect regardless of the <svg width/height>
        // attributes, which would otherwise make the preview card square.
        // We only insert the frame lazily here (after parsing the XML)
        // to keep raster-image allocation unchanged.
        let pictureChanged: Bool
        if svgDims != nil, clamp.child?.tryCast(AspectFrame.self) == nil {
            let frame = AspectFrame(ratio: Float(aspectRatio), obeyChild: false)
            frame.hexpand = true
            frame.halign = .fill
            clamp.child = nil
            frame.child = picture
            clamp.child = frame
            picture.setSizeRequest(width: -1, height: displayHeight)
            pictureChanged = true
        } else if let frame = clamp.child?.tryCast(AspectFrame.self) {
            let desiredRatio = Float(aspectRatio)
            if abs(frame.ratio - desiredRatio) > 0.001 {
                frame.ratio = desiredRatio
            }
            pictureChanged = picture.sizeRequest.height != displayHeight
            if pictureChanged {
                picture.setSizeRequest(width: -1, height: displayHeight)
            }
        } else {
            pictureChanged = picture.sizeRequest.height != displayHeight
            if pictureChanged {
                picture.setSizeRequest(width: -1, height: displayHeight)
            }
        }

        if clampChanged || pictureChanged {
            clamp.queueResize()
        }
    }

    @discardableResult
    private func applyClampSize(_ clamp: Clamp, targetSize: Int) -> Bool {
        guard clamp.maximumSize != targetSize || clamp.tighteningThreshold != targetSize else {
            return false
        }
        clamp.maximumSize = targetSize
        clamp.tighteningThreshold = targetSize
        return true
    }

    private func imageAlternativeText(alt: String, source: String?, title: String?) -> String {
        if !alt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return alt
        }
        if let title,
           !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return title
        }
        if let source,
           !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return source
        }
        return "Image"
    }

    private func imageDescription(alt: String, source: String?, title: String?) -> String {
        let descriptionParts = [alt, title].compactMap { value -> String? in
            guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return value
        }
        if descriptionParts.isEmpty {
            return source?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Image"
        }
        return descriptionParts.joined(separator: " — ")
    }

    private func makeMarkupLabel(_ markup: String) -> Label {
        let label = Label("")
        label.addCSSClass(Self.repaintBoxCSSClass)
        label.markup = markup
        label.wrap = true
        label.naturalWrapMode = .word
        label.pangoWrapMode = .wordChar
        label.xalign = 0
        label.justify = .left
        label.selectable = true
        // Rendered markdown can carry arbitrary `<a href>` schemes from
        // note content, so only forward known-safe schemes to the launcher.
        label.onActivateLink(URIScheme.allowlist(.http, .https, .mailto, .file) { [weak window] uri in
            UriLauncher(uri: uri).launch(parent: window)
        })
        return label
    }

    private func resolveImageSource(_ source: String) -> ResolvedImageSource? {
        if let remoteURL = URL(string: source),
           let scheme = remoteURL.scheme?.lowercased(),
           scheme == "http" || scheme == "https"
        {
            return .remote(remoteURL)
        }
        let expanded = (source as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return .local(URL(fileURLWithPath: expanded))
        }
        if let baseDirectory {
            // `URL.path()` returns a percent-encoded string on Swift 6;
            // FileManager.fileExists expects a decoded native path. Notes
            // stored under "My Notes/" (or any folder/filename containing
            // spaces) wouldn't be found here without `percentEncoded: false`
            // — same class of bug as issue #3 / #24.
            let noteLocalURL = baseDirectory.appendingPathComponent(expanded)
            if FileManager.default.fileExists(atPath: noteLocalURL.path(percentEncoded: false)) {
                return .local(noteLocalURL)
            }

            let sharedNotesURL = baseDirectory.deletingLastPathComponent().appendingPathComponent(expanded)
            if baseDirectory.lastPathComponent != "notes",
               FileManager.default.fileExists(atPath: sharedNotesURL.path(percentEncoded: false))
            {
                return .local(sharedNotesURL)
            }
            return .local(noteLocalURL)
        }
        return .local(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(expanded))
    }

    private func resolvedBlockImageWidth() -> Int {
        let horizontalInsets = 2 * 20 + 2 * 14
        let measured = rootScroll.width - horizontalInsets
        if measured > 0 { return measured }
        return max(rootScroll.minContentWidth - horizontalInsets, 1)
    }

    private func refreshBlockImageHeights() {
        let root = rootScroll.child ?? container
        for child in root.children() {
            guard let (clamp, picture) = firstClampWithPicture(in: child) else { continue }
            updateBlockImageSize(of: picture, clamp: clamp)
        }
    }

    private func firstClampWithPicture(in widget: Widget) -> (Clamp, Picture)? {
        if let clamp = widget.tryCast(Clamp.self),
           let picture = firstPicture(in: widget)
        {
            return (clamp, picture)
        }
        for child in widget.children() {
            if let found = firstClampWithPicture(in: child) { return found }
        }
        return nil
    }

    private func firstPicture(in widget: Widget) -> Picture? {
        if let picture = widget.tryCast(Picture.self) {
            return picture
        }
        for child in widget.children() {
            if let picture = firstPicture(in: child) {
                return picture
            }
        }
        return nil
    }
}

private extension ClosedRange<Double> {
    func shifted(by offset: Double) -> Self {
        lowerBound + offset ... upperBound + offset
    }
}
