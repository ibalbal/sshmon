import Foundation

@MainActor
public final class TerminalStore: ObservableObject {
    @Published public var sessions: [MobileTerminalSessionController] = []
    @Published public var selectedSessionID: UUID?
    @Published public var isPresentingWorkspace: Bool = false

    public init() {}

    public func openSessionForHost(
        _ hostID: UUID,
        resolvedTarget: (
            title: String,
            subtitle: String,
            transport: MobileChannelTransport,
            sshConfig: MobileBridgeSSHConfig,
            peerNodeID: String?
        )?,
        presentImmediately: Bool = true
    ) -> Bool {
        if let existing = sessions.first(where: { $0.serverID == hostID }) {
            selectedSessionID = existing.id
            if presentImmediately {
                isPresentingWorkspace = true
            }
            return true
        }
        guard let target = resolvedTarget else {
            return false
        }
        let session = MobileTerminalSessionController(
            title: target.title,
            subtitle: target.subtitle,
            transport: target.transport,
            serverID: hostID,
            peerNodeID: target.peerNodeID,
            sshConfig: target.sshConfig
        )
        wireSession(session)
        sessions.append(session)
        selectedSessionID = session.id
        if presentImmediately {
            isPresentingWorkspace = true
        }
        session.start()
        return true
    }

    public func openCustomSession(
        title: String,
        subtitle: String,
        transport: MobileChannelTransport,
        peerNodeID: String?,
        sshConfig: MobileBridgeSSHConfig,
        presentImmediately: Bool = true
    ) {
        let session = MobileTerminalSessionController(
            title: title,
            subtitle: subtitle,
            transport: transport,
            serverID: nil,
            peerNodeID: peerNodeID,
            sshConfig: sshConfig
        )
        wireSession(session)
        sessions.append(session)
        selectedSessionID = session.id
        if presentImmediately {
            isPresentingWorkspace = true
        }
        session.start()
    }

    public func closeSession(id: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[idx].stop()
        sessions.remove(at: idx)
        if selectedSessionID == id {
            selectedSessionID = sessions.last?.id
        }
        if sessions.isEmpty {
            isPresentingWorkspace = false
        }
    }

    private func wireSession(_ session: MobileTerminalSessionController) {
        session.onFontSizePersisted = { [weak self, weak session] newSize in
            guard let self else { return }
            for item in self.sessions where item !== session {
                item.applySharedFontSize(newSize)
            }
        }
    }
}
