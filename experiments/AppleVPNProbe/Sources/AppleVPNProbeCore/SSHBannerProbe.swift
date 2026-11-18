import Foundation
import Network
import Darwin

/// Reads a service identification only. Never authenticates or executes commands.
/// This uses system routing; a successful read does not prove private app routing.
@MainActor
public final class SSHBannerProbe {
    private var connection: NWConnection?
    private var continuation: CheckedContinuation<String, Error>?
    private var timeout: Task<Void, Never>?
    private var received = Data()
    private var attemptID: UUID?
    private var connectedTCP = false
    private var waitingReason: String?

    public init() {}

    public func run(target: ProbeTarget, onProgress: (@MainActor (String) -> Void)? = nil) async throws -> String {
        guard connection == nil else { throw ProbeFailure.message("SSH 探测已在执行。") }
        let requestID = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                self.attemptID = requestID
                self.connectedTCP = false
                self.waitingReason = nil
                let value = NWConnection(host: NWEndpoint.Host(target.address), port: NWEndpoint.Port(rawValue: target.port)!, using: .tcp)
                connection = value
                onProgress?("开始 TCP 探测：\(target.address):\(target.port)")
                value.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor in
                        guard let self, self.attemptID == requestID else { return }
                        switch state {
                        case .ready:
                            guard !self.connectedTCP else { return }
                            self.connectedTCP = true
                            onProgress?("TCP 已连接：\(target.address):\(target.port)；等待 SSH 服务标识")
                            self.read(requestID: requestID)
                        case .waiting(let error):
                            let reason = Self.networkDiagnostic(error)
                            if self.waitingReason != reason {
                                self.waitingReason = reason
                                onProgress?("TCP 等待可用路径：\(reason)")
                            }
                        case .failed(let error):
                            self.finish(.failure(ProbeFailure.message("目标 TCP 连接失败：\(Self.networkDiagnostic(error))")))
                        case .cancelled: self.finish(.failure(CancellationError()))
                        default: break
                        }
                    }
                }
                value.start(queue: DispatchQueue(label: "sshmon.apple-vpn.ssh-probe"))
                timeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    guard let self, self.attemptID == requestID else { return }
                    let message = self.connectedTCP
                        ? "TCP 已连接，但 10 秒内未收到有效 SSH 服务标识。"
                        : "10 秒内未建立 TCP 连接。" + (self.waitingReason.map { "等待原因：\($0)" } ?? "")
                    self.finish(.failure(ProbeFailure.message(message)))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.attemptID == requestID else { return }
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func read(requestID: UUID) {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, self.attemptID == requestID else { return }
                if let data { self.received.append(data) }
                if self.received.count > 16_384 { self.finish(.failure(ProbeFailure.message("SSH 服务标识超过探测上限。"))); return }
                let lines = String(decoding: self.received, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
                if let line = lines.dropLast().first(where: { $0.hasPrefix("SSH-") }) {
                    let value = line.trimmingCharacters(in: .newlines)
                    guard value.utf8.count <= 255, value.utf8.allSatisfy({ (32...126).contains($0) }) else {
                        self.finish(.failure(ProbeFailure.message("SSH 服务标识格式无效。"))); return
                    }
                    self.finish(.success(value)); return
                }
                if let error {
                    self.finish(.failure(ProbeFailure.message("读取 SSH 标识失败：\(Self.networkDiagnostic(error))"))); return
                }
                if complete { self.finish(.failure(ProbeFailure.message("目标关闭连接，未返回 SSH 服务标识。"))); return }
                self.read(requestID: requestID)
            }
        }
    }

    private static func networkDiagnostic(_ error: NWError) -> String {
        switch error {
        case .posix(let code): "POSIX / \(code.rawValue)"
        case .dns(let code): "DNS / \(code)"
        case .tls(let code): "TLS / \(code)"
        @unknown default: "未知网络错误"
        }
    }

    public func cancel() { finish(.failure(CancellationError())) }

    private func finish(_ result: Result<String, Error>) {
        guard let continuation else { return }
        self.continuation = nil; attemptID = nil
        timeout?.cancel(); timeout = nil
        connection?.stateUpdateHandler = nil; connection?.cancel(); connection = nil
        received.removeAll(); connectedTCP = false; waitingReason = nil
        continuation.resume(with: result)
    }
}

// The bound probe deliberately uses the native IPv4 socket option instead of
// falling back to the system-selected Network.framework path.
public struct VPNProbeInterface: Sendable, Hashable {
    public let name: String
    public let index: UInt32
    public let address: String

    public static func capture() throws -> Set<Self> {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { throw ProbeFailure.message("读取虚拟接口失败：POSIX / \(errno)") }
        defer { freeifaddrs(first) }
        var result: Set<Self> = []
        var cursor = first
        while let pointer = cursor {
            let item = pointer.pointee
            cursor = item.ifa_next
            guard let address = item.ifa_addr, Int32(address.pointee.sa_family) == AF_INET,
                  item.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let name = String(cString: item.ifa_name)
            guard name.hasPrefix("ipsec") || name.hasPrefix("utun") || name.hasPrefix("ppp") else { continue }
            var ipv4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &ipv4, &text, socklen_t(text.count)) != nil else { continue }
            let index = if_nametoindex(item.ifa_name)
            if index != 0 { result.insert(Self(name: name, index: index, address: String(cString: text))) }
        }
        return result
    }

    public static func selectNew(before: Set<Self>, after: Set<Self>) throws -> Self {
        let additions = after.subtracting(before)
        guard additions.count == 1, let selected = additions.first else {
            throw ProbeFailure.message(additions.isEmpty
                ? "未发现本次 VPN 新增的虚拟 IPv4 接口；停止指定通道探测。"
                : "本次出现多个虚拟 IPv4 接口，无法唯一确定 VPN；停止探测。")
        }
        return selected
    }
}

private final class BoundProbeCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    func check() throws {
        lock.lock(); let value = stopped; lock.unlock()
        if value { throw CancellationError() }
    }
}

@MainActor
public final class BoundSSHBannerProbe {
    private var active: BoundProbeCancellation?
    public init() {}
    public func cancel() { active?.cancel() }

    public func run(target: ProbeTarget, interface: VPNProbeInterface,
                    onProgress: @escaping @MainActor @Sendable (String) -> Void) async throws -> String {
        guard active == nil else { throw ProbeFailure.message("指定接口探测正在执行。") }
        let cancellation = BoundProbeCancellation()
        active = cancellation
        defer { active = nil }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await Task.detached {
                try await Self.probe(target: target, interface: interface, cancellation: cancellation, onProgress: onProgress)
            }.value
        } onCancel: { cancellation.cancel() }
    }

    private nonisolated static func probe(target: ProbeTarget, interface: VPNProbeInterface,
                                         cancellation: BoundProbeCancellation,
                                         onProgress: @escaping @MainActor @Sendable (String) -> Void) async throws -> String {
        try cancellation.check()
        guard try VPNProbeInterface.capture().contains(interface) else {
            throw ProbeFailure.message("所选 VPN 接口已消失或地址变化，停止探测。")
        }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw socketFailure("创建 TCP Socket") }
        defer { Darwin.close(fd) }
        var index = interface.index
        guard setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            throw socketFailure("绑定 VPN 接口")
        }
        var bound: UInt32 = 0
        var length = socklen_t(MemoryLayout<UInt32>.size)
        guard getsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &bound, &length) == 0, bound == index else {
            throw ProbeFailure.message("无法确认 Socket 接口绑定；停止探测。")
        }
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw socketFailure("设置非阻塞探测") }
        await onProgress("\(target.address):\(target.port) 已设置并核实 IP_BOUND_IF = \(interface.name)（\(index)），VPN 源地址 \(interface.address)")
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = target.port.bigEndian
        guard target.address.withCString({ inet_pton(AF_INET, $0, &remote.sin_addr) }) == 1 else {
            throw ProbeFailure.message("无效测试目标。")
        }
        let deadline = Date().addingTimeInterval(10)
        let result = withUnsafePointer(to: &remote) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            guard errno == EINPROGRESS else { throw socketFailure("指定接口 TCP 连接") }
            try wait(fd: fd, events: Int16(POLLOUT), deadline: deadline, cancellation: cancellation,
                     timeout: "指定 VPN 接口的 TCP 连接在 10 秒内未建立。")
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 else { throw socketFailure("读取 TCP 结果") }
            guard error == 0 else { throw ProbeFailure.message("指定接口 TCP 连接失败：POSIX / \(error)") }
        }
        var local = sockaddr_in()
        var localSize = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &localSize) }
        }
        var localText = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard named == 0, inet_ntop(AF_INET, &local.sin_addr, &localText, socklen_t(localText.count)) != nil,
              String(cString: localText) == interface.address else {
            throw ProbeFailure.message("TCP 源地址与所选 VPN 接口不符；停止读取。")
        }
        await onProgress("指定接口 TCP 已连接：\(target.address):\(target.port)，源地址已核对")
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            try wait(fd: fd, events: Int16(POLLIN), deadline: deadline, cancellation: cancellation,
                     timeout: "指定 VPN 接口的 TCP 已连接，但未在探测窗口内收到 SSH 标识。")
            let count = Darwin.recv(fd, &buffer, 1024, 0)
            if count == 0 { throw ProbeFailure.message("指定接口目标关闭连接，未返回 SSH 标识。") }
            if count < 0 {
                if errno == EAGAIN || errno == EINTR { continue }
                throw socketFailure("读取 SSH 标识")
            }
            received.append(contentsOf: buffer.prefix(count))
            guard received.count <= 16_384 else { throw ProbeFailure.message("SSH 服务标识超过探测上限。") }
            let lines = String(decoding: received, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
            if let line = lines.dropLast().first(where: { $0.hasPrefix("SSH-") }) {
                let banner = line.trimmingCharacters(in: .newlines)
                guard banner.utf8.count <= 255, banner.utf8.allSatisfy({ (32...126).contains($0) }) else {
                    throw ProbeFailure.message("SSH 服务标识格式无效。")
                }
                return banner
            }
        }
    }

    private nonisolated static func wait(fd: Int32, events: Int16, deadline: Date,
                                        cancellation: BoundProbeCancellation, timeout: String) throws {
        while Date() < deadline {
            try cancellation.check()
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let result = Darwin.poll(&descriptor, 1, 100)
            if result < 0 {
                if errno == EINTR { continue }
                throw socketFailure("等待 TCP 响应")
            }
            if result > 0 {
                if descriptor.revents & Int16(POLLNVAL) != 0 { throw ProbeFailure.message("探测 Socket 已失效。") }
                return
            }
        }
        throw ProbeFailure.message(timeout)
    }

    private nonisolated static func socketFailure(_ stage: String) -> ProbeFailure {
        .message("\(stage)：POSIX / \(errno)")
    }
}
