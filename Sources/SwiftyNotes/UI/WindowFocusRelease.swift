import Adwaita
import CAdwaita

// GTK does not move focus off a widget that leaves the window: the window
// keeps it as its focus widget until the next frame, then tabs into what is
// left. In the preview that lands on a selectable label, which selects its
// whole text on focus. If the removed widget is freed before that frame,
// the tab reads it after it is finalized (GNOME/gtk#5682). Dropping the
// focus while the widget is still in the window leaves GTK nothing to move;
// clearing it afterwards does not cancel the move GTK already scheduled.
extension Widget {
    /// The window's focus widget, when it is this widget or inside it.
    private var windowFocusInside: (root: OpaquePointer, focus: UnsafeMutablePointer<GtkWidget>)? {
        guard let root = gtk_widget_get_root(widgetPointer),
              let focus = gtk_root_get_focus(root),
              focus == widgetPointer || gtk_widget_is_ancestor(focus, widgetPointer) != 0
        else { return nil }
        return (root, focus)
    }

    /// Whether the window's keyboard focus is this widget or inside it.
    var containsWindowFocus: Bool {
        windowFocusInside != nil
    }

    /// Drops the window's keyboard focus if it is this widget or inside it.
    /// Call it before taking the widget out of the window.
    func releaseWindowFocus() {
        guard let (root, _) = windowFocusInside else { return }
        gtk_root_set_focus(root, nil)
    }

    /// Runs `move`, which takes this widget out of the window and puts it
    /// back elsewhere in the same window, and keeps the focus on the
    /// widget inside it that had it.
    func keepingWindowFocus(_ move: () -> Void) {
        guard let (root, focus) = windowFocusInside else {
            move()
            return
        }
        g_object_ref(focus)
        defer { g_object_unref(focus) }
        move()
        // Setting it again also cancels a move GTK scheduled when it left.
        // Grabbing it instead would select a label's whole text.
        if gtk_widget_get_root(focus) == root {
            gtk_root_set_focus(root, focus)
        }
    }
}
