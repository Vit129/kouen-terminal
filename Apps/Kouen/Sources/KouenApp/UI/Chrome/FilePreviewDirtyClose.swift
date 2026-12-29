import AppKit
import KouenCore

/// Resolves Save / Discard / Cancel prompts when closing a dirty file tab or the Files section.
@MainActor
enum FilePreviewDirtyClose {
    static func defaultConfirm(displayName: String) -> FilePreviewCoordinator.DirtyCloseChoice {
        let alert = NSAlert()
        alert.messageText = "Save changes to \"\(displayName)\"?"
        alert.informativeText = "This tab has unsaved changes. Save or Discard to resolve them, then close again."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .save
        case .alertSecondButtonReturn: return .discard
        default: return .cancel
        }
    }

    static func saveBackgroundTab(
        id: FileTabID,
        fileTabManager: FileTabManager,
        confirmOverwrite: @MainActor (String) -> Bool
    ) {
        guard let tab = fileTabManager.openTabs.first(where: { $0.id == id }),
              var buffer = fileTabManager.unsavedBuffer(for: id) else { return }
        let name = (tab.path as NSString).lastPathComponent
        let expanded = (tab.path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
        let diskText = FileEditorPersistence.load(from: url).flatMap { String(data: $0, encoding: .utf8) }
        if buffer.hasExternalDiskChange || diskText == nil || diskText != buffer.savedBaseline {
            guard confirmOverwrite(name) else {
                buffer.hasExternalDiskChange = true
                fileTabManager.setUnsavedBuffer(buffer, for: id)
                return
            }
        }
        guard FileEditorPersistence.save(buffer.text, to: expanded) else {
            DisplayMessage.show("Failed to save \(name)")
            return
        }
        fileTabManager.removeUnsavedBuffer(for: id)
        DisplayMessage.show("Saved \(name)")
    }
}
