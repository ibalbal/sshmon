import Foundation
import Observation

@Observable
@MainActor
public final class TerminalStore {
    public var sessions: [MobileTerminalSessionController] = []
    public var selectedSessionID: UUID?
    public var isPresentingWorkspace: Bool = false
    public private(set) var recentHostIDs: [UUID] = []

    public init() {
        if let raw = UserDefaults.standard.array(forKey: "ios.terminal.recentHosts.v1") as? [String] {
            recentHostIDs = raw.compactMap(UUID.init(uuidString:))
        }
    }

    private func recordRecentHost(_ hostID: UUID) {
        recentHostIDs.removeAll { $0 == hostID }
        recentHostIDs.insert(hostID, at: 0)
        if recentHostIDs.count > 5 {
            recentHostIDs = Array(recentHostIDs.prefix(5))
        }
        UserDefaults.standard.set(recentHostIDs.map(\.uuidString), forKey: "ios.terminal.recentHosts.v1")
    }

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
            recordRecentHost(hostID)
            selectedSessionID = existing.id
            if presentImmediately {
                isPresentingWorkspace = true
            }
            return true
        }
        guard let target = resolvedTarget else {
            return false
        }
        recordRecentHost(hostID)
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
