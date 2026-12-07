import AppKit
import Foundation
import Network
import Observation
import SSHMonShared

/// Manages macOS 15+ Local Network Privacy registration, diagnosis, and Settings deep-link
/// in the parent `.app` process so child helpers (`ssh`, `sshmon-netd`, and remote/local CLIs)
/// inherit Local Network permission instead of failing with `EHOSTUNREACH` (`No route to host`).
@MainActor
@Observable
final class LocalNetworkPermissionService {
    enum AuthorizationState: Equatable {
        case unknown
        case checking
        case granted
        case denied(String)
    }

    static let shared = LocalNetworkPermissionService()
    static let bonjourServiceType = BrandConstants.bonjourServiceType

    private(set) var state: AuthorizationState = .unknown

    @ObservationIgnored private var didTriggerInitialProbe = false
    @ObservationIgnored private var activeBrowser: NWBrowser?
    @ObservationIgnored private var timeoutTask: Task<Void, Never>?

    private init() {}

    var isDenied: Bool {
        if case .denied = state { return true }
        return false
    }

    var statusSummary: String {
        switch state {
        case .unknown:
            return "未检测（连接局域网主机或组网节点时自动注册权限）"
        case .checking:
            return "正在向 macOS 注册并检测「本地网络」访问权限…"
        case .granted:
            return "已获得 macOS「本地网络」访问权限"
        case .denied(let detail):
            return detail
        }
    }

    /// Triggers a lightweight Bonjour browse in the parent `.app` process so macOS registers
    /// SSH Mon in Privacy & Security -> Local Network and surfaces denial immediately.
    func triggerAuthorizationIfNeeded(force: Bool = false) {
        guard Bundle.main.bundlePath.hasSuffix(".app") else {
            return
        }
        guard force || !didTriggerInitialProbe else { return }
        didTriggerInitialProbe = true

        cancelActiveProbe()
        state = .checking

        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: Self.bonjourServiceType, domain: nil), using: params)
        activeBrowser = browser

        browser.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self, self.activeBrowser === browser else { return }
                switch newState {
                case .ready:
                    self.state = .granted
                case .waiting(let error), .failed(let error):
                    if Self.isPolicyDenied(error) {
                        self.state = .denied("未获得 macOS「本地网络」权限：请前往系统设置 → 隐私与安全性 → 本地网络，允许 SSH Mon（开启后若终端仍报 No route to host，请重连终端或重启 SSH Mon）。")
                        self.cancelActiveProbe()
                    }
                default:
                    break
                }
            }
        }
        browser.start(queue: .main)

        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2_500))
            guard let self, !Task.isCancelled else { return }
            self.cancelActiveProbe()
            if case .checking = self.state {
                self.state = .unknown
            }
        }
    }

    func openLocalNetworkSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork",
            "x-apple.systempreferences:com.apple.preference.security?Privacy"
        ]
        for raw in candidates {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    private func cancelActiveProbe() {
        timeoutTask?.cancel()
        timeoutTask = nil
        activeBrowser?.stateUpdateHandler = nil
        activeBrowser?.cancel()
        activeBrowser = nil
    }

    private static func isPolicyDenied(_ error: NWError) -> Bool {
        switch error {
        case .dns(let code):
            // kDNSServiceErr_PolicyDenied == -65570
            return code == -65570
        case .posix(let code):
            return code == .EHOSTUNREACH || code == .EACCES || code == .EPERM
        default:
            return isLikelyLocalNetworkPermissionError(error.localizedDescription)
        }
    }

    nonisolated static func isLikelyLocalNetworkPermissionError(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("no route to host")
            || lower.contains("ehostunreach")
            || lower.contains("本地网络")
            || lower.contains("local network")
            || lower.contains("policy denied")
            || lower.contains("-65570")
    }

    nonisolated static func isPrivateLANHost(_ host: String) -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasSuffix(".local") || trimmed.hasSuffix(".lan") || trimmed.hasSuffix(".home") || trimmed.hasSuffix(".internal") {
            return true
        }
        if trimmed.hasPrefix("fe80:") || trimmed.hasPrefix("fc") || trimmed.hasPrefix("fd") {
            if trimmed.contains(":") { return true }
        }
        let octets = trimmed.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else {
            return false
        }
        if octets[0] == 10 { return true }
        if octets[0] == 192 && octets[1] == 168 { return true }
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
        if octets[0] == 169 && octets[1] == 254 { return true }
        return false
    }
}
