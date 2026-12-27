import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

extension MeshDaemonController {
    // MARK: - Zero-SSHD Localhost Port Forwarding & Daemon Hibernation

    @discardableResult
    func startLocalForward(
        peerNodeID: String,
        remotePort: Int,
        localPort: Int = 0,
        openInBrowser: Bool = false
    ) async -> MeshLocalForwardStatus? {
        let trimmedPeer = peerNodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPeer.isEmpty, (1...65_535).contains(remotePort) else {
            setOperationBanner("请选择有效节点与远端端口（1–65535）。", isError: true)
            return nil
        }
        guard localPort == 0 || (1...65_535).contains(localPort) else {
            setOperationBanner("本地监听端口应为 0（自动分配）或 1–65535。", isError: true)
            return nil
        }

        if isDemo {
            let assignedLocal = localPort > 0 ? localPort : remotePort
            let demo = MeshLocalForwardStatus(
                id: "fwd-demo-\(trimmedPeer)-\(remotePort)",
                peerNodeId: trimmedPeer,
                localPort: assignedLocal,
                remotePort: remotePort,
                bindAddr: "127.0.0.1:\(assignedLocal)",
                localUrl: "http://127.0.0.1:\(assignedLocal)",
                activeConnections: 0,
                route: AirTTYRoute(kind: .meshDirect, engine: .netd, peerService: .peer, observedAt: .now)
            )
            status.localForwards.removeAll { $0.localPort == assignedLocal }
            status.localForwards.append(demo)
            setOperationBanner("演示模式：已映射 127.0.0.1:\(assignedLocal) → 远端 127.0.0.1:\(remotePort)。", isError: false)
            if openInBrowser {
                openLocalForward(demo)
            }
            return demo
        }

        isPerformingOperation = true
        defer { isPerformingOperation = false }
        guard await requireDaemon(silent: false) else { return nil }
        do {
            let req = MeshStartLocalForwardRequest(
                peerNodeId: trimmedPeer,
                remotePort: remotePort,
                localPort: localPort
            )
            let res = try await client.startLocalForward(req)
            status.localForwards = res.forwards
            if let fwd = res.forward {
                setOperationBanner("已开启本地端口转发 \(fwd.bindAddr) → 远端 127.0.0.1:\(fwd.remotePort)。", isError: false)
                if openInBrowser {
                    openLocalForward(fwd)
                }
                return fwd
            }
            return nil
        } catch {
            setOperationBanner("开启端口转发失败：\(cleanLabel(error.localizedDescription))", isError: true)
            return nil
        }
    }

    func stopLocalForward(id: String = "", localPort: Int = 0) async {
        if isDemo {
            status.localForwards.removeAll {
                (!id.isEmpty && $0.id == id) || (localPort > 0 && $0.localPort == localPort)
            }
            setOperationBanner("演示模式：已停止本地端口转发。", isError: false)
            return
        }

        isPerformingOperation = true
        defer { isPerformingOperation = false }
        do {
            let req = MeshStopLocalForwardRequest(id: id, localPort: localPort)
            let remaining = try await client.stopLocalForward(req)
            status.localForwards = remaining
            setOperationBanner("已停止本地端口转发。", isError: false)
        } catch {
            setOperationBanner("停止端口转发失败：\(cleanLabel(error.localizedDescription))", isError: true)
        }
    }

    func openLocalForward(_ forward: MeshLocalForwardStatus) {
        let raw = forward.localUrl.isEmpty ? "http://127.0.0.1:\(forward.localPort)" : forward.localUrl
        guard let url = URL(string: raw) else { return }
        NSWorkspace.shared.open(url)
    }

    func setDaemonHibernated(_ hibernate: Bool) async {
        if isDemo {
            status.hibernated = hibernate
            setOperationBanner(hibernate ? "演示模式：组网引擎已进入按需休眠。" : "演示模式：组网引擎已唤醒。", isError: false)
            return
        }
        isPerformingOperation = true
        defer { isPerformingOperation = false }
        do {
            let next = hibernate ? try await client.hibernateDaemon() : try await client.wakeDaemon()
            applyStatus(next)
            setOperationBanner(hibernate ? "组网守护已进入低功耗休眠，发起连接时将自动唤醒。" : "组网守护已唤醒并恢复实时连接。", isError: false)
        } catch {
            setOperationBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }
}
