import Foundation
import SwiftUI
import Combine
import NetworkExtension
#if canImport(AppleVPNProbeCore)
import AppleVPNProbeCore
#endif

@MainActor
final class ProbeModel: ObservableObject {
    @Published var profile: IPSecProfile?
    @Published var signing = SigningReport.current()
    @Published var apiReady = false
    @Published var busy = false
    @Published var state = "尚未检查"
    @Published var diagnostic = ""
    @Published var target = ""
    @Published var port = "22"
    @Published var username = ""
    @Published var gatewayIPv4Override = "" {
        didSet { UserDefaults.standard.set(gatewayIPv4Override, forKey: "probe.gatewayIPv4Override") }
    }
    @Published var sharedSecret = ""
    @Published var password = ""
    @Published var log: [String] = []
    @Published var baselineDescription = "未获取"
    @Published var canClean = false
    @Published var canRetrySaved = false
    @Published private var connectionStatus: NEVPNStatus = .invalid
    private let client = AppleVPNClient()
    private var baseline: NetworkSnapshot?
    private var monitor: Task<Void, Never>?
    private var bannerTask: Task<Void, Never>?
    private let bannerProbe = BoundSSHBannerProbe()
    private var bindingBaseline: Set<VPNProbeInterface>?
    private var apiError: String?
    private var lastDisconnect: String?
    private var terminating = false
    private var statusObservation: AnyCancellable?
    private var observingAttempt = false
    private var observedStarting = false

    init() {
        gatewayIPv4Override = UserDefaults.standard.string(forKey: "probe.gatewayIPv4Override") ?? ""
        statusObservation = NotificationCenter.default.publisher(for: .NEVPNStatusDidChange)
            .compactMap { notification -> (ObjectIdentifier, NEVPNStatus)? in
                guard let connection = notification.object as? NEVPNConnection else { return nil }
                // Capture at delivery time, before a sub-second failure can
                // replace connecting with disconnected on the same object.
                return (ObjectIdentifier(connection), connection.status)
            }
            .sink { [weak self] identifier, status in
                Task { @MainActor [weak self] in
                    guard let self, identifier == self.client.connectionIdentifier else { return }
                    self.connectionStatus = status
                    guard self.observingAttempt else { return }
                    if status == .connecting || status == .connected || status == .reasserting {
                        self.observedStarting = true
                    }
                    self.append("系统状态：\(Self.label(status))")
                }
            }
    }

    var canStart: Bool { !busy && apiReady && signing.readyForConnection && profile != nil && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty && !sharedSecret.isEmpty }
    var canStop: Bool { client.ownsConfiguration && connectionStatus != .disconnected && connectionStatus != .invalid }
    var effectiveGateway: String { gatewayIPv4Override.isEmpty ? (profile?.gateway ?? "—") : gatewayIPv4Override }

    func preflight() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        signing = .current(); apiReady = false; apiError = nil
        do {
            profile = try IPSecProfile.readMacService(named: "Pi")
            if username.isEmpty { username = profile?.username ?? "" }
        }
        catch { diagnostic = AppleVPNClient.diagnostic(error); append("Pi 配置读取失败：\(diagnostic)") }
        do {
            try await client.load(); apiReady = true
            connectionStatus = client.status
            append("NEVPNManager.loadFromPreferences 成功")
            if client.ownsConfiguration && client.status == .disconnected {
                lastDisconnect = await client.lastDisconnectDiagnostic()
                if let lastDisconnect { append("上次系统断开原因：\(lastDisconnect)") }
            }
        } catch {
            apiError = AppleVPNClient.diagnostic(error)
            append("原生 VPN API 读取失败：\(apiError!)")
        }
        let snapshot = await Task.detached { NetworkSnapshot.capture() }.value
        baselineDescription = snapshot.canCompare ? "可读取；当前其他 VPN 已连接 \(snapshot.connectedExternalCount) 个" : "部分基线不可读取，无法完成并行验证"
        diagnostic = signing.readyForConnection ? (apiError ?? "具备签名能力；尚未连接网关") : "缺少有效开发者签名或 Personal VPN 权限；这不代表 IPsec 协议不受支持。"
        if let lastDisconnect, signing.readyForConnection { diagnostic = "上次系统断开原因：\(lastDisconnect)" }
        state = "预检查完成；真实连接未验证"
        canClean = apiReady && client.ownsConfiguration
        canRetrySaved = apiReady && client.canReuseConfiguration
        writePreflight(snapshot: snapshot)
    }

    func start() async {
        guard canStart, let originalProfile = profile else { return }
        let probeTargets: [ProbeTarget]
        let profile: IPSecProfile
        do {
            profile = try originalProfile.applyingUsername(username).applyingGatewayIPv4(gatewayIPv4Override)
            probeTargets = target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : try ProbeTarget.parseList(target, port: port)
        }
        catch { diagnostic = AppleVPNClient.diagnostic(error); return }
        busy = true; defer { busy = false }
        baseline = await Task.detached { NetworkSnapshot.capture() }.value
        guard baseline?.canCompare == true else { diagnostic = "无法取得完整网络基线，本次不启动连接。"; return }
        append("准备独立测试配置；系统 Pi 配置保持原样")
        if baseline?.connectedExternalCount == 0 { append("其他 VPN 尚未连接：本次不能证明并行共存") }
        beginAttempt()
        do {
            let psk = sharedSecret, pass = password
            sharedSecret = ""; password = ""
            try await client.configureAndStart(profile: profile, password: pass, sharedSecret: psk)
            canClean = true
            canRetrySaved = client.canReuseConfiguration
            connectionStatus = client.status
            state = "等待系统建立 IPsec"
            lastDisconnect = nil; diagnostic = "正在向测试网关发起 IPsec 协商。"
            startMonitoring(targets: probeTargets)
        } catch {
            observingAttempt = false
            diagnostic = AppleVPNClient.diagnostic(error); append("启动失败：\(diagnostic)")
            canClean = client.ownsConfiguration
            canRetrySaved = client.canReuseConfiguration
        }
    }

    func retrySaved() async {
        guard !busy, apiReady, signing.readyForConnection, let profile else { return }
        let probeTargets: [ProbeTarget]
        do { probeTargets = target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : try ProbeTarget.parseList(target, port: port) }
        catch { diagnostic = AppleVPNClient.diagnostic(error); return }
        busy = true; defer { busy = false }
        baseline = await Task.detached { NetworkSnapshot.capture() }.value
        guard baseline?.canCompare == true else { diagnostic = "无法取得网络基线，本次不启动。"; return }
        beginAttempt()
        do {
            append("使用已保存的本次测试配置重试；不读取密码、不重新启用被禁用的配置")
            try await client.startSavedConfiguration(expectedGateway: profile.gateway, gatewayIPv4Override: gatewayIPv4Override)
            connectionStatus = client.status
            state = "等待系统建立 IPsec"
            lastDisconnect = nil; diagnostic = "正在向测试网关发起 IPsec 协商。"
            startMonitoring(targets: probeTargets)
        } catch { observingAttempt = false; diagnostic = AppleVPNClient.diagnostic(error); append("重试失败：\(diagnostic)") }
    }

    private func beginAttempt() {
        monitor?.cancel(); bannerTask?.cancel(); bannerProbe.cancel()
        observedStarting = false; observingAttempt = true
        bindingBaseline = try? VPNProbeInterface.capture()
        append("已记录连接前虚拟 IPv4 接口，用于识别本次 VPN")
    }

    private func startMonitoring(targets: [ProbeTarget]) {
        monitor?.cancel()
        monitor = Task { @MainActor [weak self] in
            let deadline = Date().addingTimeInterval(45)
            var checkedSSH = false
            var reportedChanges: Set<String> = []
            while !Task.isCancelled, let self {
                let status = self.client.status
                self.connectionStatus = status
                self.state = Self.label(status)
                if status == .connecting || status == .connected || status == .reasserting { self.observedStarting = true }
                if status == .connected {
                    let snapshot = await Task.detached { NetworkSnapshot.capture() }.value
                    guard !Task.isCancelled else { return }
                    let changes = self.baseline.map { snapshot.changes(comparedTo: $0) } ?? ["缺少连接前基线"]
                    for change in changes where !reportedChanges.contains(change) {
                        reportedChanges.insert(change); self.append("网络观察：\(change)")
                    }
                    // This is a bounded coexistence experiment: observe native
                    // routing changes, but stop if an existing VPN actually drops.
                    if self.baseline.map({ snapshot.requiresStoppingProbe(comparedTo: $0, stopOnDefaultRouteChange: false) }) != false {
                        self.diagnostic = changes.joined(separator: "；") + "。已请求停止本次验证通道。"
                        self.append(self.diagnostic); self.client.stop(); self.bannerProbe.cancel(); return
                    }
                    if !checkedSSH {
                        checkedSSH = true
                        self.append("IPsec 已连接；原有 VPN 当前已连接 \(snapshot.connectedExternalCount) 个")
                        if !changes.isEmpty { self.append("路由或 DNS 变化需要另行核对，本次不判定为完全隔离通过") }
                        if !targets.isEmpty {
                        self.bannerTask = Task { @MainActor [weak self] in
                            guard let self else { return }
                            let binding: VPNProbeInterface
                            do {
                                guard let before = self.bindingBaseline, self.client.status == .connected else {
                                    throw ProbeFailure.message("缺少连接前接口基线或 VPN 已断开；停止绑定探测。")
                                }
                                let after = try VPNProbeInterface.capture()
                                self.append("连接后的虚拟接口：" + after.map { "\($0.name) [\($0.index)] \($0.address)" }.sorted().joined(separator: "；"))
                                binding = try VPNProbeInterface.selectNew(before: before, after: after)
                                self.append("本次 VPN 新增接口：\(binding.name)；两台目标均强制绑定此接口")
                            } catch {
                                self.diagnostic = AppleVPNClient.diagnostic(error)
                                self.append(self.diagnostic); return
                            }
                            for target in targets {
                                guard !Task.isCancelled, self.client.status == .connected else { return }
                                do {
                                    let banner = try await self.bannerProbe.run(target: target, interface: binding) { [weak self] progress in self?.append(progress) }
                                    self.append("指定 VPN SSH 服务响应 [\(target.address):\(target.port)]：\(banner)")
                                    self.diagnostic = "指定 VPN 接口的 TCP/SSH 标识已验证；未登录，完整流量隔离仍待验证。"
                                } catch {
                                    if error is CancellationError { return }
                                    self.diagnostic = "指定 VPN 探测失败 [\(target.address):\(target.port)]：\(AppleVPNClient.diagnostic(error))"
                                    self.append(self.diagnostic)
                                }
                            }
                        }
                        } else {
                            self.append("未填写测试服务器 IP：本次只验证 VPN，SSH 连通性仍待测试")
                            self.diagnostic = "VPN 已连接；未执行 SSH 探测，应用私有隔离仍未证明。" + (changes.isEmpty ? "" : "路由或 DNS 有变化，作用域待核对。")
                        }
                    }
                } else if self.observedStarting && (status == .disconnected || status == .invalid) {
                    self.observingAttempt = false
                    self.append("验证通道已断开；尚未通过的项目仍待验证")
                    if let reason = await self.client.lastDisconnectDiagnostic() {
                        self.lastDisconnect = reason; self.diagnostic = reason
                        self.append("系统断开原因：\(reason)")
                    } else { self.diagnostic = "系统未提供断开原因；不能判断为密码错误。" }
                    self.bannerProbe.cancel(); return
                }
                if Date() >= deadline {
                    self.observingAttempt = false
                    self.state = "本次验证已结束"
                    self.diagnostic = checkedSSH ? "45 秒观察结束，已请求停止测试通道；各项结果见日志。" : "45 秒内未观察到连接成功；本次未通过，已请求停止测试通道。"
                    self.append(self.diagnostic)
                    if !checkedSSH, let reason = await self.client.lastDisconnectDiagnostic() {
                        self.lastDisconnect = reason
                        self.diagnostic += "系统断开原因：\(reason)"
                        self.append("系统断开原因：\(reason)")
                    }
                    self.client.stop(); self.bannerProbe.cancel(); return
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    func stop() {
        observingAttempt = false
        monitor?.cancel(); bannerTask?.cancel(); bannerProbe.cancel()
        client.stop(); state = "已请求断开验证通道"
        append("仅停止本 App 的测试连接")
    }

    func cleanup() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do {
            try await client.removeTestConfiguration(); canClean = false
            canRetrySaved = false
            append("已清理测试配置和本验证器创建的钥匙串项")
        } catch { diagnostic = AppleVPNClient.diagnostic(error); append(diagnostic) }
    }

    func prepareToTerminate() {
        guard !terminating else { return }; terminating = true
        stop()
    }

    func append(_ text: String) {
        log.append(text); if log.count > 60 { log.removeFirst(log.count - 60) }
    }

    private func writePreflight(snapshot: NetworkSnapshot) {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--report"), arguments.indices.contains(index + 1) else { return }
        let path = URL(fileURLWithPath: arguments[index + 1])
        let data: [String: Any] = ["signing_has_personal_vpn": signing.hasPersonalVPNEntitlement,
                                   "signing_has_team": signing.teamIdentifier != nil,
                                   "has_embedded_profile": signing.hasEmbeddedProfile,
                                   "signature_inspection_status": signing.inspectionStatus,
                                   "api_load_succeeded": apiReady,
                                   "api_error": apiError ?? "",
                                   "pi_metadata_readable": profile != nil,
                                   "network_baseline_readable": snapshot.canCompare,
                                   "other_connected_vpns": snapshot.connectedExternalCount,
                                   "real_gateway_verified": false,
                                   "coexistence_verified": false]
        if let encoded = try? JSONSerialization.data(withJSONObject: data, options: [.prettyPrinted, .sortedKeys]) {
            try? encoded.write(to: path, options: .atomic)
        }
    }

    private static func label(_ status: NEVPNStatus) -> String {
        switch status {
        case .invalid: "配置无效"
        case .disconnected: "未连接"
        case .connecting: "IPsec 连接中"
        case .connected: "IPsec 已连接"
        case .reasserting: "IPsec 重连中"
        case .disconnecting: "IPsec 断开中"
        @unknown default: "未知状态"
        }
    }
}
