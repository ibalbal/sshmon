import Foundation
import ObjectiveC
import Observation
import SSHMonCore
import SSHMonSSHMac

enum JumpChannelProbeState: Equatable {
    case untested, probing
    case reachable(rttMs: Int?, report: AirTTYProbeReport, testedAt: Date)
    case failed(summary: String, report: AirTTYProbeReport?, testedAt: Date)
    var isProbing: Bool { if case .probing = self { return true }; return false }
    var rttMilliseconds: Int? { if case .reachable(let ms, _, _) = self { return ms }; return nil }
}

@MainActor @Observable
final class JumpChannelProbeStore {
    var states: [UUID: JumpChannelProbeState] = [:]
    var identityMessage: String = ""
    @ObservationIgnored var tasks: [UUID: Task<Void, Never>] = [:]
}

@MainActor private var jumpProbeStoreAssocKey: UInt8 = 0

extension AppModel {
    var jumpProbeStore: JumpChannelProbeStore {
        if let existing = objc_getAssociatedObject(self, &jumpProbeStoreAssocKey) as? JumpChannelProbeStore { return existing }
        let created = JumpChannelProbeStore()
        objc_setAssociatedObject(self, &jumpProbeStoreAssocKey, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }

    func probeState(forJumpChannel id: UUID) -> JumpChannelProbeState { jumpProbeStore.states[id] ?? .untested }
    func cancelJumpChannelProbe(_ id: UUID) {
        jumpProbeStore.tasks[id]?.cancel(); jumpProbeStore.tasks[id] = nil
        if jumpProbeStore.states[id]?.isProbing == true { jumpProbeStore.states[id] = .untested }
    }

    @discardableResult
    func probeJumpChannel(_ channel: SSHJumpChannel, manualPassword: String? = nil, manualPassphrase: String? = nil, allowInteraction: Bool = true) async throws -> AirTTYProbeReport {
        let id = channel.id
        jumpProbeStore.states[id] = .probing
        do {
            let saved = jumpChannels.first { $0.id == id }
            let matchesSavedTarget = saved.map { $0.matchesConfiguration(channel) } == true
            var configuration = try jumpMaintenanceConfiguration(
                for: channel, useSavedCredentials: matchesSavedTarget && (manualPassword?.isEmpty ?? true),
                interactive: allowInteraction
            )
            if !matchesSavedTarget { configuration.credentialRef = nil }
            configuration.jumpUsesSavedCredentials = true
            configuration.passwordOverride = manualPassword
            configuration.passphraseOverride = manualPassphrase
            requestConnectionNetworkAccess(for: configuration)
            let target = try configuration.connectionTarget(credentialStore: sshMaterialStorage.silent)
            let source = configuration.credentialSource(
                target: target, registry: credentialBindingRegistry,
                credentialStore: allowInteraction ? sshMaterialStorage.interactive : sshMaterialStorage.silent
            )
            let report = try await requireConnectionService().maintenance.test(
                target, credentialSource: source, requestContext: .init(source: allowInteraction ? .foreground : .background)
            )
            try Task.checkCancellation()
            if report.ok || report.authenticated {
                let rtt = report.tcpConnectMs > 0 ? report.tcpConnectMs : report.totalMs
                jumpProbeStore.states[id] = .reachable(rttMs: rtt >= 0 ? Int(rtt) : nil, report: report, testedAt: Date())
            } else {
                let summary = report.error.isEmpty ? "跳板机认证未通过" : report.error
                jumpProbeStore.states[id] = .failed(summary: SSHOutputSanitizer.clean(summary), report: report, testedAt: Date())
            }
            return report
        } catch {
            if !Task.isCancelled {
                if allowInteraction, let error = error as? AirTTYConnError {
                    AirTTYConnectionPresentation.shared.reportOpenFailure(error, host: channel.host, username: channel.username)
                }
                let cleaned = SSHOutputSanitizer.clean(error.localizedDescription)
                jumpProbeStore.states[id] = .failed(summary: cleaned, report: nil, testedAt: Date())
            }
            throw error
        }
    }

    func jumpMaintenanceConfiguration(
        for channel: SSHJumpChannel,
        useSavedCredentials: Bool,
        interactive: Bool
    ) throws -> SSHConnectionConfiguration {
        var draft = channel
        draft.host = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.username = draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.identityFile = draft.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        if let message = draft.validationMessage { throw SSHError.invalidConfiguration(message) }
        let upstream = try draft.parentJumpChannelID.map {
            try SSHJumpChannel.resolveChain(leafID: $0, channels: jumpChannels)
        } ?? []
        return draft.configuration(
            useSavedCredentials: useSavedCredentials, allowsInteraction: interactive,
            identity: identity(for: draft.identityID), upstreamChain: upstream
        )
    }

    func triggerBackgroundJumpProbe(_ channel: SSHJumpChannel, allowInteraction: Bool = true) {
        jumpProbeStore.tasks[channel.id]?.cancel()
        jumpProbeStore.tasks[channel.id] = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.probeJumpChannel(channel, allowInteraction: allowInteraction)
            } catch {
                // The probe records its terminal state for the UI.
            }
            if !Task.isCancelled { self.jumpProbeStore.tasks[channel.id] = nil }
        }
    }
    func probeAllJumpChannels() { for channel in jumpChannels { triggerBackgroundJumpProbe(channel, allowInteraction: false) } }
}
