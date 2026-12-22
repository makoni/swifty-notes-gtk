import Adwaita
import CSpelling

/// Drag and drop of rows inside the app. The text they carry is internal, so
/// it travels as a type that only these drop targets accept.
@MainActor
extension DragSource {
    func setRowPayload(_ payload: String) {
        swifty_notes_drag_source_set_payload(UnsafeMutableRawPointer(opaquePointer), payload)
    }
}

@MainActor
extension DropTarget {
    static func forRowPayload() -> DropTarget {
        DropTarget(type: swifty_notes_drag_payload_get_type(), actions: GDK_ACTION_MOVE)
    }
}
