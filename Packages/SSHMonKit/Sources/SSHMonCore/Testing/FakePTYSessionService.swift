#if DEBUG
import Foundation

/// In-memory hosts for ConnectionService tests. Only the local host publishes SSE.
public actor FakePTYSessionService: PTYSessionService {
    private struct Session {
        var info: AirTTYPTYSessionInfo
        let baseName: String
        var handle: FakePTYHandle?
    }

    private let events: ConnectionEventStore
    private var hosts: [String: [String: Session]] = [:]

    init(events: ConnectionEventStore) { self.events = events }

    public func insert(_ info: AirTTYPTYSessionInfo, peerNodeID: String? = nil) async {
        let host = peerNodeID ?? ""
        hosts[host, default: [:]][info.ptySessionID] = Session(info: info, baseName: info.name)
        if host.isEmpty { await events.apply(.ptySession(info)) }
    }

    private func defaultName(_ base: String, on host: String, excluding id: String) -> String {
        let used = Set(hosts[host, default: [:]].values.compactMap { session in
            session.info.ptySessionID == id || session.info.exited ? nil : session.info.name
        })
        var candidate = base
        var number = 2
        while used.contains(candidate) {
            candidate = "\(base) \(number)"
            number += 1
        }
        return candidate
    }

    func opened(
        _ handle: FakePTYHandle, target: AirTTYConnectionTarget, size: TerminalSize, name: String?, labels: [String: String]
    ) async {
        guard let id = handle.ptySessionID else { return }
        let host = handle.route.engine == .netd ? target.peerNodeID ?? "" : ""
        if handle.resumed, var session = hosts[host]?[id] {
            session.handle = handle
            let changed = session.info.shellGeneration != handle.shellGeneration
            session.info.shellGeneration = handle.shellGeneration
            hosts[host]?[id] = session
            if changed && host.isEmpty { await events.apply(.ptySession(session.info)) }
            return
        }
        let now = Date()
        let device = "Fake Mac"
        let requested = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let base = requested.isEmpty ? (target.local ? device : target.host) : requested
        let title = defaultName(base, on: host, excluding: id)
        let attachments: [AirTTYPTYSessionInfo.AttachedDevice]
        if handle.initialControl.role == .controller {
            attachments = [.init(deviceName: handle.initialControl.controllerDeviceName ?? device, isController: true)]
        } else if handle.initialControl.hasActiveController {
            attachments = [
                .init(deviceName: handle.initialControl.controllerDeviceName ?? "", isController: true),
                .init(deviceName: device, isController: false)
            ]
        } else {
            attachments = [.init(deviceName: device, isController: false)]
        }
        let info = AirTTYPTYSessionInfo(
            ptySessionID: id, shellGeneration: handle.shellGeneration, name: title, nameIsDefault: true,
            opener: .init(
                kind: handle.accessScope == .guest ? .share : (host.isEmpty ? .thisDevice : .ownDevice),
                deviceName: device,
                shareID: handle.accessScope == .guest ? "fake-share" : nil,
                shareLabel: nil, shareExpiresAt: nil
            ),
            route: handle.route, serverID: target.serverID, labels: labels.isEmpty ? nil : labels,
            attachments: attachments,
            cols: UInt16(clamping: size.cols), rows: UInt16(clamping: size.rows),
            baseOffset: 0, currentOffset: 0, exited: false, exitCode: nil,
            createdAt: now, lastActivityAt: now, detachedAt: nil
        )
        hosts[host, default: [:]][id] = Session(info: info, baseName: base, handle: handle)
        if host.isEmpty { await events.apply(.ptySession(info)) }
    }

    public func list(peerNodeID: String?) async throws -> [AirTTYPTYSessionInfo] {
        hosts[peerNodeID ?? ""]?.values.map(\.info).sorted { $0.ptySessionID < $1.ptySessionID } ?? []
    }

    public func rename(
        ptySessionID: String, name: String, peerNodeID: String?
    ) async throws -> AirTTYPTYSessionInfo {
        let host = peerNodeID ?? ""
        guard var session = hosts[host]?[ptySessionID] else {
            throw AirTTYConnError(code: .sessionNotFound, message: "PTY session not found")
        }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (name.isEmpty || !title.isEmpty), title.unicodeScalars.count <= 64 else {
            throw AirTTYConnError(code: .invalidRequest, message: "Invalid PTY session name")
        }
        let next = title.isEmpty ? defaultName(session.baseName, on: host, excluding: ptySessionID) : title
        if session.info.name == next && session.info.nameIsDefault == title.isEmpty { return session.info }
        session.info.nameIsDefault = title.isEmpty
        session.info.name = next
        hosts[host]?[ptySessionID] = session
        if host.isEmpty { await events.apply(.ptySession(session.info)) }
        return session.info
    }

    public func terminate(ptySessionID: String, peerNodeID: String?) async throws {
        let host = peerNodeID ?? ""
        guard let session = hosts[host]?.removeValue(forKey: ptySessionID) else {
            throw AirTTYConnError(code: .sessionNotFound, message: "PTY session not found")
        }
        if host.isEmpty { await events.apply(.ptySessionRemoved(.init(ptySessionID: ptySessionID))) }
        await session.handle?.close()
    }
}
#endif
