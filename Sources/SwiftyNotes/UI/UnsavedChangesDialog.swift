import Adwaita
import Foundation

/// Asked when a window is about to go away and its text could not be saved.
///
/// Closing regardless used to throw the text away without a word: a full disk
/// or a read-only folder cost the user everything since the last save.
@MainActor
enum UnsavedChangesDialog {
    static func present(
        over parent: Widget,
        error: (any Error)?,
        saveElsewhereLabel: String,
        onSaveElsewhere: @escaping @MainActor () -> Void,
        onDiscard: @escaping @MainActor () -> Void,
        onClosed: @escaping @MainActor () -> Void,
    ) -> AlertDialog {
        let dialog = AlertDialog(
            heading: "Changes could not be saved".localized,
            body: error?.localizedDescription ?? "",
        )
        dialog.addResponse("cancel", label: "Keep Editing".localized)
        dialog.addResponse("discard", label: "Discard Changes".localized)
        dialog.addResponse("save-elsewhere", label: saveElsewhereLabel)
        dialog.defaultResponse = "save-elsewhere"
        dialog.closeResponse = "cancel"
        dialog.setResponseAppearance("discard", appearance: .destructive)
        dialog.setResponseAppearance("save-elsewhere", appearance: .suggested)
        dialog.onResponse { response in
            onClosed()
            switch response {
            case "discard": onDiscard()
            case "save-elsewhere": onSaveElsewhere()
            default: break
            }
        }
        dialog.present(parent)
        return dialog
    }
}

/// A window whose text has to be on disk before the app may go away.
@MainActor
protocol UnsavedChangesHolder: AnyObject {
    /// Saves what is not saved yet. When that fails, asks the user what to do
    /// with the text, calls `proceed` if they discard it, and returns `false`.
    func saveBeforeClosing(orDiscardThen proceed: @escaping @MainActor () -> Void) -> Bool

    /// Brings the window forward so its question can be seen.
    func presentForUnsavedChanges()
}
