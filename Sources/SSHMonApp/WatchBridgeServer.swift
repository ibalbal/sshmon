import AppKit
import Foundation
import SSHMonCore
import SSHMonShared
import SwiftUI

/// Legacy LAN publisher stub kept harmless/stopped after upgrading to Plan A cloud + WCSession sync.
/// Never opens TCP port 18765.
@MainActor
final class WatchBridgeServer: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var message = "局域网手动端口网关已退役，已升级为云端与蓝牙自动同步"
    @Published private(set) var token = ""
    static let port: UInt16 = 18765
    var catalog: (() -> WatchCatalog)?

    var address: String { "http://\(ProcessInfo.processInfo.hostName):\(Self.port)" }

    func start() {
        enabled = false
        message = "局域网手动端口网关已退役，请使用云端与蓝牙自动同步"
    }

    func stop() {
        enabled = false
        message = "局域网手动端口网关已退役，已升级为云端与蓝牙自动同步"
    }

    func rotateToken() {
        token = ""
    }
}

struct WatchBridgeSettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var meshController: MeshDaemonController

    private static let syncTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private var sectionBadgeText: String {
        guard meshController.status.loggedIn else { return "待登录账号" }
        guard meshController.cloudSnapshotSyncEnabled else { return "已暂停" }
        return meshController.currentSnapshotSyncIntervalSeconds <= 5 ? "活跃高刷 · 3s" : "省流盯盘 · 15s"
    }

    private var accountSubtitle: String {
        if meshController.status.loggedIn {
            let username = meshController.status.user?.username.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let userDisplay = username.isEmpty ? "当前账号" : "@\(username)"
            let serverDisplay = meshController.status.serverUrl.isEmpty ? MeshDaemonController.defaultServerURL : meshController.status.serverUrl
            return "\(userDisplay)  ·  \(serverDisplay)"
        }
        return "登录后即可将本机已配置服务器的脱敏监控摘要自动汇聚至 iPhone 与 Apple Watch"
    }

    private var liveStatusSubtitle: String {
        let lastSyncText: String
        if let syncedAt = meshController.lastSnapshotSyncAt {
            lastSyncText = "最近同步 \(Self.syncTimeFormatter.string(from: syncedAt))"
        } else if !meshController.status.loggedIn {
            lastSyncText = "登录组网账号后自动启动"
        } else if !meshController.cloudSnapshotSyncEnabled {
            lastSyncText = "自动同步已关闭"
        } else {
            lastSyncText = "等待首次同步"
        }
        return "自适应频率：15s 省流盯盘 / 3s 活跃高刷  ·  \(lastSyncText)"
    }

    private var ratePillText: String {
        guard meshController.status.loggedIn else { return "未连接" }
        guard meshController.cloudSnapshotSyncEnabled else { return "已关闭" }
        let sec = meshController.currentSnapshotSyncIntervalSeconds
        return sec <= 5 ? "\(sec)s 活跃高刷" : "\(sec)s 省流盯盘"
    }

    private var ratePillTint: Color {
        guard meshController.status.loggedIn, meshController.cloudSnapshotSyncEnabled else {
            return MonitorColor.secondary
        }
        return meshController.currentSnapshotSyncIntervalSeconds <= 5 ? MonitorColor.mint : MonitorColor.blue
    }

    var body: some View {
        SettingsSection(
            title: "多端实时云同步（iPhone · Apple Watch）",
            subtitle: "云端内存实时汇聚本机与组网节点脱敏摘要，移动端与手表端零配置即开即看。",
            badge: sectionBadgeText
        ) {
            SettingsRow(
                title: meshController.status.loggedIn ? "组网与云同步账号已就绪" : "尚未登录组网与云同步账号",
                subtitle: accountSubtitle,
                icon: nil
            ) {
                if meshController.status.loggedIn {
                    HStack(spacing: 8) {
                        SettingsTagPill(text: "已登录", tint: MonitorColor.mint)
                        Button("组网中心…") {
                            model.settingsRoute = .mesh
                        }
                        .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    }
                } else {
                    Button("前往组网中心登录…") {
                        model.settingsRoute = .mesh
                    }
                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                }
            }

            SettingsCardDivider()

            SettingsRow(
                title: "自动同步本机监控摘要至云端与移动设备（方案 A）",
                subtitle: "直接复用当前 Mac 已建立的采集会话，纯 SSH 主机与跳板内网主机均可零部署覆盖",
                icon: nil
            ) {
                Toggle(
                    "自动同步本机监控摘要至云端与移动设备（方案 A）",
                    isOn: $meshController.cloudSnapshotSyncEnabled
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            SettingsCardDivider()

            SettingsRow(
                title: "已同步服务器 \(meshController.syncedHostCount) 台",
                subtitle: liveStatusSubtitle,
                icon: nil
            ) {
                SettingsTagPill(text: ratePillText, tint: ratePillTint)
            }

            if !meshController.snapshotSyncError.isEmpty {
                SettingsNote(
                    text: "最近一次云端摘要同步提示：\(meshController.snapshotSyncError)",
                    icon: "exclamationmark.triangle",
                    tone: MonitorColor.copper
                )
            }

            SettingsNote(
                text: "仅上传 CPU / 内存 / 磁盘 / 网速脱敏读数；SSH 地址、账号密码与私钥严格保留在本机钥匙串。Apple Watch 由 iPhone 蓝牙点对点自动配对推送，无需手动配置端口与令牌。",
                icon: "lock.shield"
            )
        }
    }
}
