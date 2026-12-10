import Foundation
import Observation
import SSHMonCore
import SSHMonShared
import SwiftUI

@MainActor
@Observable
final class AirTTYBypassPreferences {
    private(set) var value: AirTTYConnectionPreferences?
    private(set) var error: String?
    private(set) var isBusy = false

    var canEdit: Bool { value?.bypassTUNSupported == true && !isBusy }

    func refresh(using service: (any ConnectionPreferencesService)?) async {
        await perform(using: service) { try await $0.get() }
    }

    func setGlobal(_ enabled: Bool, using service: (any ConnectionPreferencesService)?) async {
        await update(using: service) { $0.bypassTUN = enabled }
    }

    func setOverride(
        _ override: AirTTYBypassOverride,
        for serverID: UUID,
        using service: (any ConnectionPreferencesService)?
    ) async {
        await update(using: service) {
            $0.perHost[serverID.uuidString] = override == .inherit ? nil : override
        }
    }

    private func update(
        using service: (any ConnectionPreferencesService)?,
        change: (inout AirTTYConnectionPreferences) -> Void
    ) async {
        guard canEdit else { return }
        await perform(using: service) { service in
            var current = try await service.get()
            value = current
            guard current.bypassTUNSupported else { return current }
            change(&current)
            try await service.update(current)
            return current
        }
    }

    private func perform(
        using service: (any ConnectionPreferencesService)?,
        operation: @MainActor (any ConnectionPreferencesService) async throws -> AirTTYConnectionPreferences
    ) async {
        guard !isBusy else { return }
        guard let service else {
            error = L10n.tr("连接服务不可用")
            return
        }
        isBusy = true
        error = nil
        defer { isBusy = false }
        do {
            value = try await operation(service)
        } catch {
            self.error = L10n.format("无法读取或保存连接偏好：%@", error.localizedDescription)
        }
    }
}

struct AirTTYGlobalBypassToggle: View {
    let preferences: AirTTYBypassPreferences
    let service: (any ConnectionPreferencesService)?

    var body: some View {
        Toggle("绕过系统 TUN", isOn: Binding(
            get: { preferences.value?.bypassTUN == true },
            set: { enabled in Task { await preferences.setGlobal(enabled, using: service) } }
        ))
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.small)
        .disabled(!preferences.canEdit)
        .accessibilityHint(preferences.value?.bypassTUNSupported == false ? Text("当前平台不支持 TUN 绕过。") : Text(""))
        .onAppear { Task { await preferences.refresh(using: service) } }
    }
}

struct AirTTYBypassPreferenceFeedback: View {
    let preferences: AirTTYBypassPreferences

    var body: some View {
        Group {
            if preferences.value?.bypassTUNSupported == false {
                Text("当前平台不支持 TUN 绕过。")
            }
            if let error = preferences.error {
                Text(verbatim: error)
            } else if preferences.isBusy && preferences.value == nil {
                Text("正在读取连接偏好…")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct AirTTYGlobalBypassSection: View {
    let preferences: AirTTYBypassPreferences
    let service: (any ConnectionPreferencesService)?

    var body: some View {
        SettingsSection(title: "连接链路与系统 TUN 绕过（macOS）", subtitle: nil, badge: nil) {
            SettingsRow(
                title: "SSH 与组网连接绕过系统 TUN",
                subtitle: "仅作用于本机建立的连接。可在服务器检查器为单台服务器覆盖此偏好。"
            ) {
                AirTTYGlobalBypassToggle(preferences: preferences, service: service)
            }
            AirTTYBypassPreferenceFeedback(preferences: preferences)
        }
    }
}
