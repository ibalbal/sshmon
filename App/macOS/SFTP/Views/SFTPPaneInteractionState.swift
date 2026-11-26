import Foundation
import Observation
import SSHMonCore

/// Encapsulates transient inline-editing and drawer UI state for `SSHSFTPPane`
/// so the view's `@State` and `@FocusState` storage stay strictly `private`.
@MainActor
@Observable
final class SFTPPaneInteractionState {
    var editingPath = false
    var pathDraft = ""
    var showSearch = false
    var creatingFolder = false
    var newFolderName = ""
    var renamingEntry: SFTPDirectoryEntry?
    var renameDraft = ""
    var chmodEntry: SFTPDirectoryEntry?
    var chmodDraft = ""
    var pendingDeleteEntries: [SFTPDirectoryEntry] = []
    var confirmingDiscardEditor = false
    var isDropTargeted = false
    var transfersExpanded = true

    func resetTransientPrompts() {
        editingPath = false
        creatingFolder = false
        renamingEntry = nil
        chmodEntry = nil
        pendingDeleteEntries = []
    }
}
