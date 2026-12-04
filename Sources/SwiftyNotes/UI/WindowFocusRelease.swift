import Adwaita
import CAdwaita

@MainActor
extension Widget {
    /// Drops the window's keyboard focus if it sits in this widget or one
    /// of its descendants. Call it right before the widget leaves the window.
    ///
    /// GTK does not move focus off a widget that leaves the window right
    /// away: the window keeps it as its focus widget until the next frame,
    /// then tabs forward into whatever is left. Swapping the editor pane for
    /// the preview made that tab land on the preview's first heading, a
    /// selectable label, which selects its whole text on focus. And if the
    /// removed pane is freed before that frame, the window's reference is
    /// the focus widget's last: moving focus to the label finalizes it while
    /// `gtk_label_grab_focus` still holds it as the previous focus, and GTK
    /// reads freed memory (`gtk_widget_is_ancestor: assertion
    /// 'GTK_IS_WIDGET (widget)' failed`).
    func releaseWindowFocus() {
        guard let root = gtk_widget_get_root(widgetPointer),
              let focus = gtk_root_get_focus(root),
              focus == widgetPointer || gtk_widget_is_ancestor(focus, widgetPointer) != 0
        else { return }
        gtk_root_set_focus(root, nil)
    }
}
