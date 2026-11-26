import Foundation
import Observation
import SSHMonShared

/// Legacy LAN publisher stub kept harmless/stopped after upgrading to Plan A cloud + WCSession sync.
/// Never opens TCP port 18765.
@MainActor
@Observable
final class WatchBridgeServer {
    private(set) var enabled = false
    private(set) var message = "局域网手动端口网关已退役，已升级为云端与蓝牙自动同步"
    private(set) var token = ""
    static let port: UInt16 = 18765
    @ObservationIgnored var catalog: (() -> WatchCatalog)?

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
