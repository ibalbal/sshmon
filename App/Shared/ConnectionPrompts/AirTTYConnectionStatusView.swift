import Foundation
import SSHMonCore
import SwiftUI

enum AirTTYConnectionSurface: String, CaseIterable, Hashable, Sendable {
    case terminal
    case sftp
    case fleet
}

enum AirTTYConnectionStatus: Equatable, Sendable {
    case openDenied(AirTTYDenyReason)
    case streamDenied(AirTTYDenyReason, AirTTYConnectionSurface)
    case reconnecting(queuedBytes: Int, queueFull: Bool, elapsedSeconds: Int)
    case serviceRestarting(queuedBytes: Int, queueFull: Bool = false)
    case sessionReplaced
    case inputDiscarded
    case authFailed
    case authRequired
    case transportRecovering
    case offline
    case loading
    case empty

    var isModal: Bool {
        switch self {
        case .openDenied, .authFailed, .authRequired, .transportRecovering: true
        default: false
        }
    }

    var blocksInput: Bool {
        switch self {
        case .openDenied, .streamDenied, .authFailed, .authRequired, .transportRecovering:
            true
        case .reconnecting(_, let queueFull, _), .serviceRestarting(_, let queueFull):
            queueFull
        default:
            false
        }
    }
}

enum AirTTYConnectionStatusAction: Equatable, Sendable {
    case close
    case reconnectNow
    case openConnections
}

struct AirTTYConnectionStatusView: View {
    let state: AirTTYConnectionStatus
    let host: String
    var denialDetail: AirTTYDenyDetail? = nil
    var allowsOpenHost = true
    var action: ((AirTTYConnectionStatusAction) -> Void)? = nil

    @Environment(\.timeZone) private var timeZone
    @Environment(\.locale) private var locale

    private var copy: AirTTYConnectionPromptText { .init(locale: locale) }

    var body: some View {
        let status = presentation
        if state.isModal {
            modal(status)
        } else {
            banner(status)
        }
    }

    private func modal(_ status: AirTTYConnectionStatusPresentation) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .vertical) {
                modalInformation(status)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    modalInformation(status)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            if action != nil {
                Divider()
                    .accessibilityHidden(true)
                modalActions(status)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(macOS)
        .onExitCommand { action?(.close) }
        #endif
    }

    private func modalInformation(_ status: AirTTYConnectionStatusPresentation) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(copy("prompt.connectTo", host))
                .airttyConnectionPromptFont(.title2, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
            information(status)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func modalActions(_ status: AirTTYConnectionStatusPresentation) -> some View {
        if allowsOpenHost, status.action == .openConnections {
            #if os(iOS)
            VStack(spacing: 6) {
                statusButton(.openConnections, title: copy("reconnect.openHost"), fullWidth: true)
                statusButton(.close, title: copy("denial.close"), fullWidth: true)
            }
            #else
            ViewThatFits(in: .horizontal) {
                HStack {
                    statusButton(.close, title: copy("denial.close"))
                    openHostButton
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .trailing, spacing: 6) {
                    openHostButton
                    statusButton(.close, title: copy("denial.close"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            #endif
        } else {
            #if os(iOS)
            statusButton(.close, title: copy("denial.close"), fullWidth: true)
            #else
            statusButton(.close, title: copy("denial.close"))
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
            #endif
        }
    }

    #if os(macOS)
    private var openHostButton: some View {
        statusButton(.openConnections, title: copy("reconnect.openHost"))
            .keyboardShortcut(.defaultAction)
    }
    #endif

    private func banner(_ status: AirTTYConnectionStatusPresentation) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            information(status)
            if action != nil, status.action == .reconnectNow {
                statusButton(.reconnectNow, title: copy("reconnect.reconnectNow"))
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

    private func information(_ status: AirTTYConnectionStatusPresentation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(status.title)
                    .accessibilityAddTraits(state.isModal ? .isHeader : [])
            } icon: {
                Image(systemName: status.symbol)
                    .foregroundStyle(status.warning ? Color.red : Color.primary)
                    .accessibilityHidden(true)
            }
            .airttyConnectionPromptFont(.headline, weight: .semibold)

            if let message = status.message {
                Text(message)
                    .airttyConnectionPromptFont(.body)
            }
            if status.queuedBytes > 0 {
                let bytes = status.queuedBytes.formatted(.number.locale(locale))
                Label {
                    Text(copy("reconnect.queued"))
                } icon: {
                    Image(systemName: "keyboard")
                        .accessibilityHidden(true)
                }
                .airttyConnectionPromptFont(.subheadline, weight: .medium)
                .accessibilityValue(copy("reconnect.queuedDiagnostic", bytes))
            }
            if let guidance = status.guidance {
                Text(guidance)
                    .airttyConnectionPromptFont(.subheadline)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func statusButton(
        _ command: AirTTYConnectionStatusAction,
        title: String,
        fullWidth: Bool = false
    ) -> some View {
        let button = Button {
            action?(command)
        } label: {
            #if os(iOS)
            Text(title)
                .airttyConnectionPromptFont(.body)
                .frame(minWidth: 44, maxWidth: fullWidth ? .infinity : nil, minHeight: 44)
                .contentShape(Rectangle())
            #else
            Text(title)
                .airttyConnectionPromptFont(.body)
                .frame(minWidth: 28, minHeight: 28)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
            #endif
        }

        if command == .openConnections || (command == .close && state == .authFailed) {
            button.buttonStyle(.borderedProminent)
                .tint(.airttyConnectionActionFill)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}

private struct AirTTYConnectionStatusPresentation {
    let symbol: String
    let title: String
    var message: String? = nil
    var guidance: String? = nil
    var queuedBytes = 0
    var warning = false
    var action: AirTTYConnectionStatusAction? = nil
}

private extension AirTTYConnectionStatusView {
    var presentation: AirTTYConnectionStatusPresentation {
        switch state {
        case .openDenied(let reason):
            return .init(
                symbol: "lock.slash",
                title: copy("denial.title"),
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
            let seconds = elapsedSeconds.formatted(.number.locale(locale))
            return .init(
                symbol: "arrow.triangle.2.circlepath",
                title: copy("reconnect.title"),
                message: copy("reconnect.elapsed", seconds),
                guidance: queueFull ? copy("reconnect.queueFull") : nil,
                queuedBytes: queuedBytes,
                action: .reconnectNow
            )
        case .serviceRestarting(let queuedBytes, let queueFull):
            return .init(
                symbol: "arrow.triangle.2.circlepath",
                title: copy("reconnect.restarting"),
                message: copy("reconnect.restartingGuidance"),
                guidance: queueFull ? copy("reconnect.queueFull") : nil,
                queuedBytes: queuedBytes,
                action: .reconnectNow
            )
        case .sessionReplaced:
            return .init(
                symbol: "terminal",
                title: copy("reconnect.sessionReplaced"),
                message: copy("reconnect.inputDiscarded"),
                guidance: copy("reconnect.sessionReplacedGuidance")
            )
        case .inputDiscarded:
            return .init(
                symbol: "keyboard",
                title: copy("reconnect.inputDiscardedTitle"),
                message: copy("reconnect.inputDiscarded")
            )
        case .authFailed:
            return .init(
                symbol: "key.slash",
                title: copy("reconnect.authFailed"),
                message: copy("reconnect.authFailedMessage"),
                guidance: copy("reconnect.authFailedGuidance"),
                warning: true
            )
        case .transportRecovering:
            return .init(symbol: "arrow.triangle.2.circlepath", title: copy("reconnect.title"))
        case .authRequired:
            return .init(
                symbol: "key",
                title: copy("reconnect.authRequired"),
                message: copy("reconnect.authRequiredMessage"),
                guidance: allowsOpenHost ? copy("reconnect.authRequiredGuidance") : nil,
                action: .openConnections
            )
        case .offline:
            return .init(
                symbol: "wifi.slash",
                title: copy("attention.offline"),
                message: copy("attention.offlineGuidance")
            )
        case .loading:
            return .init(
                symbol: "arrow.triangle.2.circlepath",
                title: copy("attention.loading")
            )
        case .empty:
            return .init(
                symbol: "checkmark.circle",
                title: copy("attention.empty"),
                message: copy("attention.emptyGuidance")
            )
        }
    }

    func streamTitle(_ surface: AirTTYConnectionSurface) -> String {
        switch surface {
        case .terminal: copy("denial.terminalTitle")
        case .sftp: copy("denial.fileTitle")
        case .fleet: copy("denial.fleetTitle")
        }
    }

    func streamGuidance(_ surface: AirTTYConnectionSurface) -> String {
        switch surface {
        case .terminal:
            copy("denial.terminalGuidance")
        case .sftp:
            copy("denial.fileGuidance")
        case .fleet:
            copy("denial.fleetGuidance")
        }
    }

    func denialMessage(_ reason: AirTTYDenyReason) -> String {
        copy.denialMessage(reason, detail: denialDetail, timeZone: timeZone)
    }

    func denialGuidance(_ reason: AirTTYDenyReason) -> String {
        switch reason {
        case .notPermitted, .revoked:
            copy("denial.askOwner")
        case .expired:
            copy("denial.renew")
        case .deviceRemoved:
            copy("denial.requestRejoin")
        case .unidentified:
            copy("denial.checkAccount")
        }
    }
}
