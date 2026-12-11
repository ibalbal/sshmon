import SSHMonCore
import SwiftUI

struct AirTTYBypassSettingsRow: View {
    @State private var preferences: AirTTYConnectionPreferences?
    @State private var loadError: String?
    @State private var isSaving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let preferences {
                Toggle("绕过系统 TUN", isOn: Binding(
                    get: { preferences.bypassTUN },
                    set: { enabled in Task { await setBypass(enabled) } }
                ))
                .disabled(!preferences.bypassTUNSupported || isSaving)
                .frame(minHeight: MobileMetrics.minTapSize)

                if !preferences.bypassTUNSupported {
                    Text("当前平台不支持 TUN 绕过。")
                        .font(.footnote)
                        .foregroundStyle(MobilePalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if loadError == nil {
                ProgressView("正在读取连接偏好…")
            }
            if let loadError {
                Label(loadError, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .task { await load() }
    }

    private func load() async {
        do {
            preferences = try await MobileBridgeClient.connectionClient().preferences.get()
            loadError = nil
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
    }

    private func setBypass(_ enabled: Bool) async {
        guard preferences?.bypassTUNSupported == true, !isSaving else { return }
        isSaving = true
        loadError = nil
        defer { isSaving = false }
        do {
            let service = try MobileBridgeClient.connectionClient().preferences
            var current = try await service.get()
            if current.bypassTUNSupported {
                current.bypassTUN = enabled
                try await service.update(current)
            }
            preferences = current
        } catch {
            loadError = error.localizedDescription
        }
    }
}
