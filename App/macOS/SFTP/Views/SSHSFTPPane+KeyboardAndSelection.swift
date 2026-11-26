import AppKit
import SwiftUI
import SSHMonCore
import SSHMonSSHMac

extension SSHSFTPPane {
    // MARK: - Keyboard Navigation, Row Selection & Inline Submissions

    func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard activeFocusedField == nil, session.editingDocument == nil else {
            if press.key == .escape, session.editingDocument != nil {
                requestCloseTextEditor()
                return .handled
            }
            return .ignored
        }
        guard canOperateFiles else { return .ignored }

        if press.modifiers == .command {
            switch press.characters.lowercased() {
            case "r":
                session.refresh()
                return .handled
            case "c":
                if !selectedEntries.isEmpty {
                    copyString(selectedEntries.map(\.path).joined(separator: "\n"))
                    return .handled
                }
            default:
                break
            }
            if press.key == .upArrow {
                session.goUp()
                return .handled
            }
            if press.key == .downArrow, let first = selectedEntries.first {
                activateEntry(first)
                return .handled
            }
            if press.key == .delete {
                if !selectedEntries.isEmpty {
                    ui.pendingDeleteEntries = selectedEntries
                    return .handled
                }
            }
            return .ignored
        }

        if press.modifiers.isEmpty {
            switch press.key {
            case .upArrow:
                stepSelection(by: -1)
                return .handled
            case .downArrow:
                stepSelection(by: 1)
                return .handled
            case .return:
                if let first = selectedEntries.first {
                    activateEntry(first)
                    return .handled
                }
            case .space:
                guard ui.pendingDeleteEntries.isEmpty, session.pendingUploadConflict == nil else {
                    return .ignored
                }
                if let first = selectedEntries.first, !first.navigatesAsDirectory {
                    session.toggleQuickLook(for: first)
                    return .handled
                }
            case .escape:
                if session.isQuickLookVisible {
                    session.closeQuickLook()
                    return .handled
                }
            default:
                break
            }
        }
        return .ignored
    }

    func handleSelectionChangedForQuickLook() {
        guard session.isQuickLookVisible,
              let first = selectedEntries.first,
              !first.navigatesAsDirectory else {
            return
        }
        session.updateQuickLookIfVisible(for: first)
    }

    func stepSelection(by delta: Int) {
        let list = entries
        guard !list.isEmpty else { return }
        if let current = selectedEntries.first,
           let idx = list.firstIndex(where: { $0.path == current.path }) {
            let nextIdx = min(max(0, idx + delta), list.count - 1)
            session.selectedPaths = [list[nextIdx].path]
        } else {
            session.selectedPaths = [list[delta >= 0 ? 0 : list.count - 1].path]
        }
    }

    func toggleSelection(for entry: SFTPDirectoryEntry) {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if flags.contains(.command) {
            if !session.selectedPaths.insert(entry.path).inserted {
                session.selectedPaths.remove(entry.path)
            }
        } else if flags.contains(.shift),
                  let anchorPath = session.selectedPaths.first,
                  let anchorIdx = entries.firstIndex(where: { $0.path == anchorPath }),
                  let targetIdx = entries.firstIndex(where: { $0.path == entry.path }) {
            let lo = min(anchorIdx, targetIdx)
            let hi = max(anchorIdx, targetIdx)
            session.selectedPaths = Set(entries[lo...hi].map(\.path))
        } else {
            session.selectedPaths = [entry.path]
        }
    }

    func activateEntry(_ entry: SFTPDirectoryEntry) {
        if entry.navigatesAsDirectory {
            session.navigate(to: entry.path)
        } else {
            session.promptAndDownload(entries: [entry], in: NSApp.keyWindow)
        }
    }

    func beginCreateFolder() {
        ui.newFolderName = ""
        ui.creatingFolder = true
        ui.renamingEntry = nil
        ui.chmodEntry = nil
        activeFocusedField = .newFolder
    }

    func submitCreateFolder() {
        let name = ui.newFolderName
        Task {
            if await session.createFolder(named: name) {
                ui.creatingFolder = false
                ui.newFolderName = ""
            }
        }
    }

    func submitRename(_ entry: SFTPDirectoryEntry) {
        let targetName = ui.renameDraft
        Task {
            if await session.renameEntry(entry, to: targetName) {
                ui.renamingEntry = nil
            }
        }
    }

    func submitChmod(_ entry: SFTPDirectoryEntry) {
        let draft = ui.chmodDraft
        Task {
            if await session.changePermissions(for: entry, octalString: draft) {
                ui.chmodEntry = nil
            }
        }
    }
}
