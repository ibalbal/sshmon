import Foundation
import Network
import Security
import ServerMonitorShared
import SwiftUI
import AppKit

/// Opt-in, read-only LAN publisher. No listeners are created during initialization.
@MainActor
final class WatchBridgeServer: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var message = "共享已关闭"
    @Published private(set) var token = ""
    static let port: UInt16 = 18765
    var catalog: (() -> WatchCatalog)?
    private var listener: NWListener?
    private struct Client {
        let connection: NWConnection
        var header = Data()
        var timeout: Task<Void, Never>?
    }
    private var clients: [UUID: Client] = [:]
    private let credentialQuery: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "local.servermonitor.watch.publisher", kSecAttrAccount as String: "access-token"]

    var address: String { "http://\(ProcessInfo.processInfo.hostName):\(Self.port)" }

    func start() {
        guard listener == nil else { return }
        do {
            try loadToken()
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = false
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: Self.port)!)
            self.listener = listener
            enabled = true; message = "正在开启共享…"
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                MainActor.assumeIsolated {
                    guard let self, self.listener === listener else { return }
                    switch state {
                    case .ready: self.message = "共享已开启 · 仅供可信局域网使用"
                    case .failed: self.stop(); self.message = "共享无法启动，请检查端口 18765 是否被占用。"
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated { self?.accept(connection) }
            }
            listener.start(queue: .main)
        } catch { enabled = false; message = "共享无法启动：\(error.localizedDescription)" }
    }

    func stop() {
        listener?.cancel(); listener = nil
        for id in Array(clients.keys) { close(id) }
        enabled = false; message = "共享已关闭"
    }

    func rotateToken() {
        let wasEnabled = enabled
        stop()
        let result = SecItemDelete(credentialQuery as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else {
            message = "访问令牌重置失败，请稍后重试。"; return
        }
        token = ""
        do { try loadToken(); if wasEnabled { start() } }
        catch { message = "无法保存新令牌，请稍后重试。" }
    }

    private func loadToken() throws {
        var query = credentialQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, let value = String(data: data, encoding: .utf8), value.count >= 32 {
            token = value; return
        }
        guard status == errSecItemNotFound else { throw BridgeError.keychain }
        var random = [UInt8](repeating: 0, count: 24)
        guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else { throw BridgeError.keychain }
        let value = random.map { String(format: "%02x", $0) }.joined()
        var fields = credentialQuery
        fields[kSecValueData as String] = Data(value.utf8)
        fields[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(fields as CFDictionary, nil) == errSecSuccess else { throw BridgeError.keychain }
        token = value
    }

    private func accept(_ connection: NWConnection) {
        guard enabled, clients.count < 8 else { connection.cancel(); return }
        let id = UUID()
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.close(id)
        }
        clients[id] = Client(connection: connection, timeout: timeout)
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state { case .failed, .cancelled: self?.close(id); default: break }
            }
        }
        connection.start(queue: .main)
        receive(id)
    }

    private func receive(_ id: UUID) {
        guard let client = clients[id] else { return }
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 2_048) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, var client = self.clients[id] else { return }
                if let data { client.header.append(data) }
                self.clients[id] = client
                guard client.header.count <= WatchBridgeRequest.maximumHeaderBytes else { self.reply(id, status: 400); return }
                if let range = client.header.range(of: Data("\r\n\r\n".utf8)) {
                    self.reply(id, status: WatchBridgeRequest.status(header: client.header.subdata(in: 0..<range.upperBound), token: self.token))
                } else if complete || error != nil { self.close(id) }
                else { self.receive(id) }
            }
        }
    }

    private func reply(_ id: UUID, status: Int) {
        guard let client = clients[id] else { return }
        var status = status
        var body = Data()
        if status == 200 {
            if let value = try? catalog?().encoded() { body = value }
            else { status = 503 }
        }
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 404: "Not Found", 405: "Method Not Allowed", 503: "Service Unavailable"][status] ?? "Error"
        var response = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        response.append(body)
        client.connection.send(content: response, completion: .contentProcessed { [weak self] _ in
            MainActor.assumeIsolated { self?.close(id) }
        })
    }

    private func close(_ id: UUID) {
        guard let client = clients.removeValue(forKey: id) else { return }
        client.timeout?.cancel(); client.connection.cancel()
    }
    private enum BridgeError: Error, LocalizedError {
        case keychain
        var errorDescription: String? { "无法读取或保存访问令牌到钥匙串。" }
    }
}

struct WatchBridgeSettingsView: View {
    @ObservedObject var bridge: WatchBridgeServer
    let isDemo: Bool
    @State private var copiedToken = false
    @State private var copiedAddress = false

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsSection(
                title: "局域网快照共享网关",
                subtitle: "开启后允许同一局域网内的 Apple Watch 拉取脱敏指标快照，不暴露任何 SSH 地址、用户名或密码。",
                badge: bridge.enabled ? "端口 18765 运行中" : "默认关闭"
            ) {
                SettingsRow(
                    title: "向 Apple Watch 共享监控快照",
                    subtitle: isDemo ? "Mac 演示模式不启动外部监听端口。" : bridge.message,
                    icon: "applewatch.radiowaves.left.and.right"
                ) {
                    Toggle("向 Apple Watch 共享监控数据", isOn: Binding(get: { bridge.enabled }, set: { $0 ? bridge.start() : bridge.stop() }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(isDemo)
                }

                if bridge.enabled {
                    SettingsCardDivider()
                    SettingsRow(title: "局域网服务地址", subtitle: "若 .local 域名解析受限，可替换为本机私有 IPv4 地址（端口 18765）。", icon: "network") {
                        HStack(spacing: 8) {
                            Text(bridge.address)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(SettingsPalette.fieldBorder, lineWidth: 1) }

                            Button(copiedAddress ? "已复制" : "复制地址") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(bridge.address, forType: .string)
                                copiedAddress = true
                            }
                            .controlSize(.small)
                        }
                    }

                    SettingsCardDivider()
                    SettingsRow(title: "只读访问令牌 (Keychain)", subtitle: "存储于本机钥匙串，重置令牌会立即使旧手表连接失效。", icon: "key.horizontal") {
                        HStack(spacing: 8) {
                            Text(String(repeating: "•", count: 14))
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(MonitorColor.secondary)
                            Button(copiedToken ? "已复制" : "复制令牌") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(bridge.token, forType: .string)
                                copiedToken = true
                            }
                            .controlSize(.small)
                            Button("重置令牌") {
                                bridge.rotateToken()
                                copiedToken = false
                            }
                            .controlSize(.small)
                        }
                    }

                    SettingsCallout(
                        text: "在手表端打开「连接设置」→ 选择「Mac 共享」，填入上方地址与令牌即可。此 HTTP 通道仅限可信局域网使用，请勿配置公网端口转发。",
                        icon: "lock.trianglebadge.exclamationmark",
                        tint: MonitorColor.blue
                    )
                }
            }

            SettingsSection(title: "Apple Watch 双数据源架构", subtitle: "手表端支持分别保存两套独立数据源配置，切换时不覆盖已有凭据。") {
                SettingsRow(
                    title: "模式一 · Mac 局域网共享",
                    subtitle: "零服务端部署，直接复用当前 Mac 已建立的 SSH 采集会话；要求 Mac 保持在线并运行监控。",
                    icon: "laptopcomputer"
                ) {
                    SettingsTagPill(text: "LAN 只读", tint: MonitorColor.mint)
                }
                SettingsCardDivider()
                SettingsRow(
                    title: "模式二 · 服务器 HTTPS 直连",
                    subtitle: "在 Linux 主机部署项目附带的轻量 watch-agent 并配置受信任 HTTPS，手表可在蜂窝或外网独立刷新，无需 Mac 在线。",
                    icon: "server.rack"
                ) {
                    SettingsTagPill(text: "全天候独立", tint: MonitorColor.blue)
                }
            }
        }
        .task(id: copiedToken) {
            guard copiedToken else { return }
            try? await Task.sleep(for: .seconds(2))
            copiedToken = false
        }
        .task(id: copiedAddress) {
            guard copiedAddress else { return }
            try? await Task.sleep(for: .seconds(2))
            copiedAddress = false
        }
    }
}
