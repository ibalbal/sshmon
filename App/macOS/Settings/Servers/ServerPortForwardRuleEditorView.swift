import SwiftUI
import SSHMonCore

/// Expanded editor form for a single TCP / SOCKS5 / Unix Domain Socket (`streamlocal`) forward rule.
struct ServerPortForwardRuleEditorView: View {
    @Binding var rule: SSHPortForwardRule
    let meshPeer: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text("模式")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: 48, alignment: .leading)
                Menu {
                    Button("本地端口转发 (-L · 访问远端 TCP 端口)") {
                        rule.kind = .local
                        if meshPeer {
                            rule.bindHost = "127.0.0.1"
                            rule.targetHost = "127.0.0.1"
                            rule.bindSocketPath = ""
                            rule.targetSocketPath = ""
                        }
                    }
                    if !meshPeer {
                        Button("远端端口转发 (-R · 暴露本机 TCP 端口)") { rule.kind = .remote }
                        Button("动态 SOCKS5 代理 (-D)") { rule.kind = .dynamicSOCKS5 }
                        Divider()
                        Button("本地 Unix 套接字转发 (-L · 如 docker.sock)") {
                            rule.kind = .localUnix
                            if rule.bindSocketPath.isEmpty { rule.bindSocketPath = "/tmp/sshmon-docker.sock" }
                            if rule.targetSocketPath.isEmpty { rule.targetSocketPath = "/var/run/docker.sock" }
                        }
                        Button("远端 Unix 套接字转发 (-R · 暴露本机 Socket)") {
                            rule.kind = .remoteUnix
                            if rule.bindSocketPath.isEmpty { rule.bindSocketPath = "/tmp/remote-service.sock" }
                            if rule.targetSocketPath.isEmpty { rule.targetSocketPath = "/tmp/local-service.sock" }
                        }
                    }
                } label: {
                    Text(rule.kind.title)
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                Text("备注")
                    .font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary)
                    .frame(width: 48, alignment: .leading)
                SettingsTextInput(
                    title: rule.kind.isUnixSocket ? "选填，如 Docker Socket / GPG Agent" : "选填，如 PostgreSQL / 代理",
                    text: $rule.label
                )
            }

            if rule.kind.usesBindSocket {
                HStack(spacing: 8) {
                    Text(rule.kind == .localUnix ? "本机路径" : "远端路径")
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                        .frame(width: 48, alignment: .leading)
                    SettingsTextInput(
                        title: rule.kind == .localUnix ? "/tmp/sshmon-docker.sock" : "/tmp/remote.sock",
                        text: $rule.bindSocketPath,
                        monospaced: true
                    )
                }
            } else {
                HStack(spacing: 8) {
                    Text("监听")
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                        .frame(width: 48, alignment: .leading)
                    if meshPeer {
                        Text("127.0.0.1").font(.system(.body, design: .monospaced))
                    } else {
                        SettingsTextInput(title: "127.0.0.1", text: $rule.bindHost, monospaced: true)
                    }
                    SettingsPortInput(value: $rule.bindPort, title: "监听端口")
                        .frame(width: 68)
                }
            }

            if rule.kind != .dynamicSOCKS5 {
                if rule.kind.usesTargetSocket {
                    HStack(spacing: 8) {
                        Text(rule.kind == .localUnix ? "远端路径" : "本机路径")
                            .font(.system(size: 11))
                            .foregroundStyle(MonitorColor.secondary)
                            .frame(width: 48, alignment: .leading)
                        SettingsTextInput(
                            title: rule.kind == .localUnix ? "/var/run/docker.sock" : "/tmp/local.sock",
                            text: $rule.targetSocketPath,
                            monospaced: true
                        )
                    }
                } else {
                    HStack(spacing: 8) {
                        Text("目标")
                            .font(.system(size: 11))
                            .foregroundStyle(MonitorColor.secondary)
                            .frame(width: 48, alignment: .leading)
                        if meshPeer {
                            Text("127.0.0.1").font(.system(.body, design: .monospaced))
                        } else {
                            SettingsTextInput(title: "127.0.0.1 或内网 IP", text: $rule.targetHost, monospaced: true)
                        }
                        SettingsPortInput(value: $rule.targetPort, title: "目标端口")
                            .frame(width: 68)
                    }
                }
            }
        }
    }
}
