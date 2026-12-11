import Foundation
import SSHMonCore
import SwiftUI

enum AirTTYPrototypeStreamSurface: String, CaseIterable, Hashable, Sendable {
    case terminal
    case sftp
    case fleet
}

enum AirTTYPrototypeConnectionState: Equatable, Sendable {
    case openDenied(AirTTYDenyReason)
    case streamDenied(AirTTYDenyReason, AirTTYPrototypeStreamSurface)
    case reconnecting(queuedBytes: Int, queueFull: Bool, elapsedSeconds: Int)
    case serviceRestarting(queuedBytes: Int)
    case sessionReplaced
    case authFailed
    case authRequired
    case offline
    case loading
    case empty

    var isModal: Bool {
        switch self {
        case .openDenied, .authFailed, .authRequired: true
        default: false
        }
    }

    var blocksInput: Bool {
        switch self {
        case .openDenied, .streamDenied, .authFailed, .authRequired:
            true
        case .reconnecting(_, let queueFull, _):
            queueFull
        default:
            false
        }
    }
}

enum AirTTYPrototypeStatusAction: Equatable, Sendable {
    case close
    case reconnectNow
    case openConnections
}

struct AirTTYConnectionStatusPrototype: View {
    let state: AirTTYPrototypeConnectionState
    let host: String
    let language: AirTTYPrototypeLanguage
    var denialDetail: AirTTYDenyDetail? = nil
    let action: (AirTTYPrototypeStatusAction) -> Void

    @Environment(\.timeZone) private var timeZone

    var body: some View {
        let status = presentation
        if state.isModal {
            modal(status)
        } else {
            banner(status)
        }
    }

    private func modal(_ status: AirTTYPrototypeStatusPresentation) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .vertical) {
                modalInformation(status)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    modalInformation(status)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            Divider()
                .accessibilityHidden(true)
            modalActions(status)
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(macOS)
        .onExitCommand { action(.close) }
        #endif
    }

    private func modalInformation(_ status: AirTTYPrototypeStatusPresentation) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(language.text("Connect to \(host)", "连接 \(host)"))
                .airttyPrototypeFont(.title2, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            information(status)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func modalActions(_ status: AirTTYPrototypeStatusPresentation) -> some View {
        if status.action == .openConnections {
            #if os(iOS)
            VStack(spacing: 6) {
                statusButton(.openConnections, title: language.text("Open Host", "打开主机"), fullWidth: true)
                statusButton(.close, title: language.text("Close", "关闭"), fullWidth: true)
            }
            #else
            ViewThatFits(in: .horizontal) {
                HStack {
                    statusButton(.close, title: language.text("Close", "关闭"))
                    openHostButton
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .trailing, spacing: 6) {
                    openHostButton
                    statusButton(.close, title: language.text("Close", "关闭"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            #endif
        } else {
            #if os(iOS)
            statusButton(.close, title: language.text("Close", "关闭"), fullWidth: true)
            #else
            statusButton(.close, title: language.text("Close", "关闭"))
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
            #endif
        }
    }

    #if os(macOS)
    private var openHostButton: some View {
        statusButton(.openConnections, title: language.text("Open Host", "打开主机"))
            .keyboardShortcut(.defaultAction)
    }
    #endif

    private func banner(_ status: AirTTYPrototypeStatusPresentation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            information(status)
            if status.action == .reconnectNow {
                statusButton(.reconnectNow, title: language.text("Reconnect Now", "立即重连"))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.primary.opacity(0.20))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func information(_ status: AirTTYPrototypeStatusPresentation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(status.title)
                    .accessibilityAddTraits(state.isModal ? .isHeader : [])
            } icon: {
                Image(systemName: status.symbol)
                    .foregroundStyle(status.warning ? Color.red : Color.primary)
                    .accessibilityHidden(true)
            }
            .airttyPrototypeFont(.headline, weight: .semibold)

            if let message = status.message {
                Text(message)
                    .airttyPrototypeFont(.body)
            }
            if let queue = status.queue {
                Label {
                    Text(queue)
                } icon: {
                    Image(systemName: "keyboard")
                        .accessibilityHidden(true)
                }
                .airttyPrototypeFont(.subheadline, weight: .medium)
            }
            if let guidance = status.guidance {
                Text(guidance)
                    .airttyPrototypeFont(.subheadline)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func statusButton(
        _ command: AirTTYPrototypeStatusAction,
        title: String,
        fullWidth: Bool = false
    ) -> some View {
        let button = Button {
            action(command)
        } label: {
            #if os(iOS)
            Text(title)
                .airttyPrototypeFont(.body)
                .frame(minWidth: 44, maxWidth: fullWidth ? .infinity : nil, minHeight: 44)
                .contentShape(Rectangle())
            #else
            Text(title)
                .airttyPrototypeFont(.body)
                .frame(minWidth: 28, minHeight: 28)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
            #endif
        }

        if command == .openConnections || (command == .close && state == .authFailed) {
            button.buttonStyle(.borderedProminent)
                .tint(.airttyPrototypeActionFill)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}

private struct AirTTYPrototypeStatusPresentation {
    let symbol: String
    let title: String
    var message: String? = nil
    var guidance: String? = nil
    var queue: String? = nil
    var warning = false
    var action: AirTTYPrototypeStatusAction? = nil
}

private extension AirTTYConnectionStatusPrototype {
    var presentation: AirTTYPrototypeStatusPresentation {
        switch state {
        case .openDenied(let reason):
            return .init(
                symbol: "lock.slash",
                title: language.text("Access Denied", "访问被拒绝"),
                message: denialMessage(reason),
                guidance: denialGuidance(reason),
                warning: true
            )
        case .streamDenied(let reason, let surface):
            return .init(
                symbol: "lock.slash",
                title: streamTitle(surface),
                message: denialMessage(reason),
                guidance: "\(streamGuidance(surface)) \(denialGuidance(reason))",
                warning: true
            )
        case .reconnecting(let queuedBytes, let queueFull, let elapsedSeconds):
            let seconds = elapsedSeconds.formatted(.number.locale(language.locale))
            return .init(
                symbol: "arrow.triangle.2.circlepath",
                title: language.text("Reconnecting…", "正在重新连接…"),
                message: language.text("Waiting for \(seconds) s", "已等待 \(seconds) 秒"),
                guidance: queueFull ? language.text(
                    "The queue is full. New input won’t be accepted until you reconnect.",
                    "输入队列已满。重新连接前暂停接收新输入。"
                ) : nil,
                queue: queueLabel(queuedBytes),
                action: .reconnectNow
            )
        case .serviceRestarting(let queuedBytes):
            return .init(
                symbol: "arrow.triangle.2.circlepath",
                title: language.text("Restarting Connection Service…", "连接服务重启中…"),
                message: language.text("Your terminal will reconnect automatically.", "终端将自动重新连接。"),
                queue: queueLabel(queuedBytes),
                action: .reconnectNow
            )
        case .sessionReplaced:
            return .init(
                symbol: "terminal",
                title: language.text("New Terminal Session", "已打开新的终端会话"),
                message: language.text(
                    "Input entered while disconnected wasn’t sent.",
                    "断线期间输入的内容未发送。"
                ),
                guidance: language.text(
                    "Review the new terminal before entering commands again.",
                    "请先查看新的终端会话，再重新输入命令。"
                )
            )
        case .authFailed:
            return .init(
                symbol: "key.slash",
                title: language.text("Authentication Failed", "认证失败"),
                message: language.text("The host rejected your credentials.", "主机未接受你的登录凭据。"),
                guidance: language.text(
                    "Check the host’s login settings before connecting again.",
                    "请检查此主机的登录设置，再重新连接。"
                ),
                warning: true
            )
        case .authRequired:
            return .init(
                symbol: "key",
                title: language.text("Authentication Required", "需要认证"),
                message: language.text(
                    "This host needs you to authenticate in AirTTY.",
                    "此主机需要你在 AirTTY 中完成认证。"
                ),
                guidance: language.text(
                    "Open the host to start an interactive connection.",
                    "打开主机后可开始交互式连接。"
                ),
                action: .openConnections
            )
        case .offline:
            return .init(
                symbol: "wifi.slash",
                title: language.text("Offline", "当前离线"),
                message: language.text(
                    "Check your network connection to reach this host.",
                    "请检查网络连接，再访问此主机。"
                )
            )
        case .loading:
            return .init(
                symbol: "arrow.triangle.2.circlepath",
                title: language.text("Checking for Requests…", "正在检查认证请求…")
            )
        case .empty:
            return .init(
                symbol: "checkmark.circle",
                title: language.text("No Pending Requests", "没有待处理的认证请求"),
                message: language.text(
                    "Hosts that need your attention will appear here.",
                    "需要你处理的主机会显示在这里。"
                )
            )
        }
    }

    func streamTitle(_ surface: AirTTYPrototypeStreamSurface) -> String {
        switch surface {
        case .terminal: language.text("Terminal Access Ended", "终端访问已结束")
        case .sftp: language.text("File Access Ended", "文件访问已结束")
        case .fleet: language.text("Monitoring Access Ended", "监控访问已结束")
        }
    }

    func streamGuidance(_ surface: AirTTYPrototypeStreamSurface) -> String {
        switch surface {
        case .terminal:
            language.text("Output is preserved. Input is disabled.", "已保留终端输出，无法继续输入。")
        case .sftp:
            language.text("Transfers stopped. Review unfinished files.", "传输已停止，请查看未完成的文件。")
        case .fleet:
            language.text("Updates stopped. The last readings are out of date.", "监控已停止更新，最后一次读数已过期。")
        }
    }

    func denialMessage(_ reason: AirTTYDenyReason) -> String {
        switch reason {
        case .notPermitted:
            language.text("This device hasn’t given you access.", "对方设备未授权你访问此功能。")
        case .revoked:
            if let date = denialDetail?.revokedAt {
                language.text("Access was revoked (\(formatted(date))).", "访问权限已被对方撤销（\(formatted(date))）。")
            } else {
                language.text("Access was revoked.", "访问权限已被对方撤销。")
            }
        case .expired:
            if let date = denialDetail?.expiresAt {
                language.text("Access expired at \(formatted(date)).", "访问权限已于 \(formatted(date)) 到期。")
            } else {
                language.text("Access expired.", "访问权限已到期。")
            }
        case .deviceRemoved:
            language.text("This device was removed from the network.", "此设备已从对方的网络中移除。")
        case .unidentified:
            language.text("This device couldn’t be verified.", "无法验证此设备的身份。")
        }
    }

    func denialGuidance(_ reason: AirTTYDenyReason) -> String {
        switch reason {
        case .notPermitted, .revoked:
            language.text("Ask the owner for access.", "请联系对方设备的所有者申请访问。")
        case .expired:
            language.text("Ask the owner to renew your access.", "请联系所有者续期。")
        case .deviceRemoved:
            language.text(
                "Ask the network owner to add this device again.",
                "请联系网络所有者重新添加此设备。"
            )
        case .unidentified:
            language.text(
                "Check which account is signed in on this device.",
                "请检查此设备当前登录的账户。"
            )
        }
    }

    func queueLabel(_ queuedBytes: Int) -> String? {
        guard queuedBytes > 0 else { return nil }
        let bytes = queuedBytes.formatted(.number.locale(language.locale))
        return language.text("Input Queued · \(bytes) Bytes", "输入已排队 · \(bytes) 字节")
    }

    func formatted(_ date: Date) -> String {
        let style = Date.FormatStyle(
            date: .abbreviated,
            time: .shortened,
            locale: language.locale,
            timeZone: timeZone
        ).timeZone(.specificName(.short))
        return date.formatted(style)
    }
}
