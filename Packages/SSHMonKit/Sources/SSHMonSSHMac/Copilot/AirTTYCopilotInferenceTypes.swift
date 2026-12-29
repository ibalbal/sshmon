#if os(macOS)
import Darwin
import Foundation
import os
import SSHMonCore

public struct AirTTYCopilotInferenceRequest: Equatable, Sendable {
    public let task: AirTTYCopilotTask
    public let prompt: String
    public let maxNewTokens: Int
    public let temperature: Double

    public init(
        task: AirTTYCopilotTask,
        prompt: String,
        maxNewTokens: Int? = nil,
        temperature: Double = 0.0
    ) {
        self.task = task
        self.prompt = prompt
        self.maxNewTokens = maxNewTokens ?? task.maxNewTokens
        self.temperature = temperature
    }
}

public struct AirTTYCopilotInferenceResult: Equatable, Sendable {
    public let content: String
    public let tierUsed: AirTTYCopilotModelTier
    public let modelFileName: String
    public let firstTokenProbability: Double?
    public let latencyMilliseconds: Double

    public init(
        content: String,
        tierUsed: AirTTYCopilotModelTier,
        modelFileName: String,
        firstTokenProbability: Double?,
        latencyMilliseconds: Double
    ) {
        self.content = content
        self.tierUsed = tierUsed
        self.modelFileName = modelFileName
        self.firstTokenProbability = firstTokenProbability
        self.latencyMilliseconds = latencyMilliseconds
    }
}

public enum AirTTYCopilotTierState: Equatable, Sendable {
    case unconfigured
    case standby(modelName: String, sizeText: String)
    case starting(modelName: String)
    case ready(modelName: String, port: UInt16, lastLatencyMs: Double?)
    case failed(String)

    public var summaryLabel: String {
        switch self {
        case .unconfigured: return "未找到模型"
        case .standby(let name, let sz): return "待命 · \(name) (\(sz))"
        case .starting(let name): return "正在加载 · \(name)…"
        case .ready(let name, _, let ms):
            if let ms { return String(format: "已加载 · %@ (%.0f ms)", name, ms) }
            return "已加载 · \(name)"
        case .failed(let msg): return "异常 · \(msg)"
        }
    }
}

public enum AirTTYCopilotInferenceError: Error, LocalizedError, Equatable, Sendable {
    case masUnsupported
    case runtimeUnavailable(String)
    case startupFailed(String)
    case requestFailed(String)

    public var errorDescription: String? {
        switch self {
        case .masUnsupported:
            return "App Store 沙盒版不支持启动外部 llama-server 进程。"
        case .runtimeUnavailable(let msg), .startupFailed(let msg), .requestFailed(let msg):
            return msg
        }
    }
}

public protocol AirTTYCopilotInferencing: Sendable {
    func updateConfiguration(customModelDirectory: String, customServerPath: String) async
    func inventory() async -> AirTTYCopilotRuntimeInventory
    func tierStates() async -> [AirTTYCopilotModelTier: AirTTYCopilotTierState]
    func complete(_ request: AirTTYCopilotInferenceRequest) async throws -> AirTTYCopilotInferenceResult
    func shutdownAll() async
}

// MARK: - Loopback Socket, Readiness & Subprocess Reaping Helpers

extension AirTTYLocalLlamaServerService {
    nonisolated static func waitForServerReady(
        process: Process,
        port: UInt16,
        session: URLSession,
        timeout: Duration
    ) async throws {
        let healthURL = URL(string: "http://127.0.0.1:\(port)/health")!
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if !process.isRunning {
                throw AirTTYCopilotInferenceError.startupFailed("llama-server 退出码 \(process.terminationStatus)")
            }
            var req = URLRequest(url: healthURL)
            req.timeoutInterval = 1.0
            if let (_, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                return
            }
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(120))
        }
        throw AirTTYCopilotInferenceError.startupFailed("等待 llama-server 就绪超时")
    }

    nonisolated static func allocateLoopbackPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AirTTYCopilotInferenceError.startupFailed("无法分配本地环回套接字") }
        defer { _ = Darwin.close(fd) }
        var reuse: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else { throw AirTTYCopilotInferenceError.startupFailed("绑定 127.0.0.1 临时端口失败") }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &len) }
        }
        guard nameRC == 0 else { throw AirTTYCopilotInferenceError.startupFailed("读取本地临时端口号失败") }
        return UInt16(bigEndian: addr.sin_port)
    }

    nonisolated static func terminateProcessCleanly(
        _ process: Process,
        pidRegistry: OSAllocatedUnfairLock<Set<pid_t>>
    ) async {
        let pid = process.processIdentifier
        defer {
            if pid > 0 { _ = pidRegistry.withLock { $0.remove(pid) } }
        }
        guard process.isRunning else { return }
        if pid > 0 { _ = Darwin.kill(pid, SIGTERM) }
        for _ in 0..<15 {
            if !process.isRunning { return }
            await Task.detached { try? await Task.sleep(for: .milliseconds(80)) }.value
        }
        if process.isRunning && pid > 0 {
            _ = Darwin.kill(pid, SIGKILL)
            process.waitUntilExit()
        }
    }

    nonisolated static func trimStopTokens(_ raw: String) -> String {
        var out = raw
        for stop in [AirTTYCopilotPacket.endToken, "<|end|>"] {
            if let r = out.range(of: stop) { out = String(out[..<r.lowerBound]) }
        }
        while out.last == "\n" || out.last == "\r" { out.removeLast() }
        return out
    }

    nonisolated static func extractFirstTokenProb(from obj: [String: Any]) -> Double? {
        guard let probs = obj["completion_probabilities"] as? [[String: Any]],
              let first = probs.first,
              let top = first["top_logprobs"] as? [[String: Any]],
              let top0 = top.first,
              let logprob = (top0["logprob"] as? NSNumber)?.doubleValue else { return nil }
        return Foundation.exp(logprob)
    }
}
#endif
