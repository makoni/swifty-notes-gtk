#if !os(macOS)
import Adwaita
import CAdwaita
import Foundation
@testable import SwiftyNotes
import Testing

/// GTK 4.24's GL and Vulkan renderers leave a pixel row of a moved label's
/// old glyphs behind unless something else repaints the label's box (see
/// the `preview-repaint-box` rule in `MarkdownPreview`). The leftover only
/// shows on screen, so these tests check what prevents it: every text
/// label of the preview draws a fill over its whole box.
@Suite(.serialized)
struct PreviewRepaintBoxTests {
    @Test("every text label of the preview fills its whole box") @MainActor
    func everyPreviewLabelFillsItsBox() throws {
        let app = Application(id: "me.spaceinbox.swiftynotes.tests.repaint-box")
        try app.register()
        let preview = MarkdownPreview(remoteImageLoader: { _, _ in })
        let window = ApplicationWindow(application: app)
        defer { window.close() }
        window.setDefaultSize(width: 700, height: 900)
        window.setContent(preview.rootScroll)
        preview.attach(to: window)
        window.present()

        let markdown = """
        # Title with $x$

        A paragraph.

        > A quote.

        | L | R |
        |:--|--:|
        | a | 1 |

        ```swift
        let a = 1
        ```

        $$\\frac{1}{3}$$

        - [x] done task
        - [ ] open task

        - plain item
        """
        preview.render(blocks: MarkdownRenderer().blocks(for: markdown, darkAppearance: false))
        MainContext.pump(for: .milliseconds(120))

        let labels = Self.labels(in: preview.rootScroll).filter { gtk_widget_get_width($0.widgetPointer) > 0 }
        // The heading, paragraph, quote, table, badge, formula, two task
        // markers, two task texts and the plain list.
        #expect(labels.count >= 12)
        for label in labels {
            #expect(label.hasCSSClass(MarkdownPreview.repaintBoxCSSClass), "\(label.text)")
            #expect(Self.fillsItsBox(label), "\(label.text)")
        }
    }

    @MainActor
    private static func labels(in widget: Widget) -> [Label] {
        var result: [Label] = []
        if let label = widget.tryCast(Label.self) {
            result.append(label)
        }
        for child in widget.children() {
            result += labels(in: child)
        }
        return result
    }

    /// Whether the label's own drawing holds a colour node as large as the
    /// label.
    @MainActor
    private static func fillsItsBox(_ label: Label) -> Bool {
        let width = Float(gtk_widget_get_width(label.widgetPointer))
        let height = Float(gtk_widget_get_height(label.widgetPointer))
        guard let paintable = gtk_widget_paintable_new(label.widgetPointer) else { return false }
        defer { g_object_unref(UnsafeMutableRawPointer(paintable)) }
        let snapshot = gtk_snapshot_new()
        gdk_paintable_snapshot(paintable, snapshot, Double(width), Double(height))
        guard let node = gtk_snapshot_free_to_node(snapshot) else { return false }
        defer { gsk_render_node_unref(node) }
        return containsColorNode(node) { bounds in
            bounds.size.width >= width && bounds.size.height >= height
        }
    }

    private static func containsColorNode(_ node: OpaquePointer, where matches: (graphene_rect_t) -> Bool) -> Bool {
        switch gsk_render_node_get_node_type(node) {
        case GSK_COLOR_NODE:
            var bounds = graphene_rect_t()
            gsk_render_node_get_bounds(node, &bounds)
            return matches(bounds)
        case GSK_CONTAINER_NODE:
            return (0 ..< gsk_container_node_get_n_children(node)).contains { index in
                gsk_container_node_get_child(node, index).map { containsColorNode($0, where: matches) } ?? false
            }
        case GSK_TRANSFORM_NODE:
            return gsk_transform_node_get_child(node).map { containsColorNode($0, where: matches) } ?? false
        case GSK_OPACITY_NODE:
            return gsk_opacity_node_get_child(node).map { containsColorNode($0, where: matches) } ?? false
        case GSK_CLIP_NODE:
            return gsk_clip_node_get_child(node).map { containsColorNode($0, where: matches) } ?? false
        case GSK_ROUNDED_CLIP_NODE:
            return gsk_rounded_clip_node_get_child(node).map { containsColorNode($0, where: matches) } ?? false
        default:
            return false
        }
    }
}
#endif
