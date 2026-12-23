import AppKit
import SSHMonCore
import SwiftUI

@MainActor
final class MacSessionCommand: NSObject {
    let action: TerminalSessionAction
    let perform: @MainActor () -> Void

    init(_ action: TerminalSessionAction, perform: @escaping @MainActor () -> Void) {
        self.action = action
        self.perform = perform
    }

    var title: String {
        switch action {
        case .focus: "显示标签页"
        case .attach: "接回"
        case .viewHistory: "查看上次画面"
        case .rename: "重命名…"
        case .terminate: "结束会话…"
        case .forgetHistory: "忘记会话…"
        case .detach: "分离会话（保留后台运行）"
        case .closeDisplay: "关闭显示"
        case .retryRemoval: "重试删除"
        case .revokeShare: "撤销共享…"
        case .reconnectNew: "新建 Shell"
        }
    }

    var destructive: Bool {
        [.terminate, .forgetHistory, .revokeShare].contains(action)
    }

    @objc private func invoke(_ sender: NSMenuItem) { perform() }

    func item() -> NSMenuItem {
        let item = NSMenuItem(title: AppLanguageStore.shared.tr(title), action: #selector(invoke(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = self
        return item
    }
}

struct MacSessionMenu: View {
    let commands: [MacSessionCommand]
    var body: some View {
        ForEach(commands, id: \.action) { command in
            Button(LocalizedStringKey(command.title), role: command.destructive ? .destructive : nil,
                   action: command.perform)
        }
    }
}

extension AppModel {
    func bindManagement(to terminal: SSHShellView) {
        terminal.sessionCommands = { [weak self, weak terminal] in
            guard let self, let terminal, let row = self.directoryRows.first(where: {
                guard let ref = $0.openTab else { return false }
                if ref.paneID == nil { return self.workbenchApp.localPTYSessions[ref.tabID]?.terminal === terminal }
                return self.directoryPane(ref)?.terminal === terminal
            }) else { return [] }
            return self.commands(for: row, in: terminal.window)
        }
    }

    func commands(for row: TerminalSessionRow, in window: NSWindow?) -> [MacSessionCommand] {
        let login = trustedIdentityProvider.activeLogin
        guard !sessionCatalog.running.contains(row.id) else { return [] }
        let order: [TerminalSessionAction] = [.attach, .focus, .viewHistory, .rename, .detach, .closeDisplay,
            .reconnectNew, .forgetHistory, .terminate, .revokeShare, .retryRemoval]
        return order.filter(row.actions.contains).map { action in
            MacSessionCommand(action) { [weak self, weak window] in
                guard let self, login == self.trustedIdentityProvider.activeLogin else { return }
                self.requestManagement(action, row: row, in: window)
            }
        }
    }

    func commandsForTab(_ id: UUID) -> [MacSessionCommand] {
        if let tab = workbenchApp.localTabs[id] { return tab.displaySession.terminal.sessionCommands() }
        return session(byTabID: id)?.splitContainer.displaySession.terminal.sessionCommands() ?? []
    }
}

@MainActor
final class MacSessionMenuBar: NSMenu, NSMenuDelegate {
    weak var model: AppModel?
    init(model: AppModel?) {
        self.model = model
        super.init(title: "管理会话")
        delegate = self
    }

    required init(coder: NSCoder) { super.init(coder: coder) }

    func menuNeedsUpdate(_ menu: NSMenu) {
        removeAllItems()
        guard let model else { return }
        for row in model.managedRows {
            let commands = model.commands(for: row, in: NSApp.keyWindow)
            guard !commands.isEmpty else { continue }
            let entry = addItem(withTitle: "\(model.locationName(for: row)) · \(model.sessionName(row))", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            for command in commands { submenu.addItem(command.item()) }
            entry.submenu = submenu
        }
        if items.isEmpty { addItem(withTitle: "暂无可管理的会话", action: nil, keyEquivalent: "") }
    }
}
