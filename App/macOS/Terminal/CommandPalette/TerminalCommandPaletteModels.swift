import AppKit
import Foundation
import SSHMonCore

enum TerminalPaletteCategory: String, CaseIterable, Sendable {
    case approval
    case tab
    case server
    case split
    case snippet
    case action

    var badgeTitle: String {
        switch self {
        case .approval: return "待拍板"
        case .tab: return "标签页"
        case .server: return "服务器"
        case .split: return "分屏"
        case .snippet: return "片段"
        case .action: return "操作"
        }
    }

    var basePriorityBoost: Int {
        switch self {
        case .approval: return 90
        case .tab: return 45
        case .snippet: return 35
        case .server: return 30
        case .split: return 22
        case .action: return 18
        }
    }
}

enum TerminalPaletteMode: Equatable {
    case browse
    case variablePrompt(TerminalSnippet)
    case createSnippet
}

struct TerminalPaletteItem: Identifiable {
    let id: String
    let category: TerminalPaletteCategory
    let title: String
    let subtitle: String
    let icon: String
    let shortcutHint: String?
    let isAlertTint: Bool
    let searchKeywords: String
    let snippet: TerminalSnippet?
    let perform: @MainActor (_ executeCommand: Bool) -> Void

    init(
        id: String,
        category: TerminalPaletteCategory,
        title: String,
        subtitle: String = "",
        icon: String,
        shortcutHint: String? = nil,
        isAlertTint: Bool = false,
        searchKeywords: String = "",
        snippet: TerminalSnippet? = nil,
        perform: @escaping @MainActor (_ executeCommand: Bool) -> Void
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.shortcutHint = shortcutHint
        self.isAlertTint = isAlertTint
        self.searchKeywords = searchKeywords
        self.snippet = snippet
        self.perform = perform
    }
}

@MainActor
final class CommandPalettePanel: NSPanel {
    var onEscapePressed: (() -> Void)?
    var onDidResignKey: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .popUpMenu
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = true
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscapePressed?()
    }

    override func resignKey() {
        super.resignKey()
        onDidResignKey?()
    }
}
