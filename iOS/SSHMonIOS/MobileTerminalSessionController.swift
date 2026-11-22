import CryptoKit
import Foundation
import SSHMonMobileCore
import SwiftTerm

@MainActor
public final class MobileTerminalSessionController: ObservableObject, Identifiable {
    public enum ConnectionPhase: Equatable {
        case connecting
        case awaitingHostTrust(MobilePromptEvent)
        case connected
        case exited(Int)
        case failed(String)
    }

    public let id: UUID = UUID()
    public let title: String
    public let subtitle: String
    public let transport: MobileChannelTransport
    public let serverID: UUID?
    public let peerNodeID: String?
    public let sshConfig: MobileBridgeSSHConfig

    @Published public private(set) var phase: ConnectionPhase = .connecting
    @Published public var dynamicTitle: String = ""
    @Published public var isScrollLocked: Bool = false
    @Published public var scrolledLinesFromBottom: Int = 0
    @Published public var isCtrlActive: Bool = false
    @Published public var currentCols: Int = 80
    @Published public var currentRows: Int = 24
    @Published public var pendingMultilinePaste: (text: String, lineCount: Int)?

    public weak var attachedTerminalView: MobileTerminalView?

    private final class OutputCoalescer: @unchecked Sendable {
        private let lock = NSLock()
        private var chunks: [Data] = []
        private var totalBytes = 0
        private var flushScheduled = false

        func enqueue(_ chunk: Data) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if !chunks.isEmpty, totalBytes + chunk.count <= 65_536 {
                chunks[chunks.count - 1].append(chunk)
            } else {
                chunks.append(chunk)
            }
            totalBytes += chunk.count
            let shouldSchedule = !flushScheduled
            flushScheduled = true
            return shouldSchedule
        }

        func drain() -> [Data] {
            lock.lock()
            defer { lock.unlock() }
            let out = chunks
            chunks.removeAll(keepingCapacity: true)
            totalBytes = 0
            flushScheduled = false
            return out
        }

        func reset() {
            lock.lock()
            chunks.removeAll()
            totalBytes = 0
            flushScheduled = false
            lock.unlock()
        }
    }

    private var handle: Int64 = 0
    private var readerTask: Task<Void, Never>?
    private var bufferedOutput: [Data] = []
    private let outputCoalescer = OutputCoalescer()

    public init(
        title: String,
        subtitle: String,
        transport: MobileChannelTransport,
        serverID: UUID? = nil,
        peerNodeID: String? = nil,
        sshConfig: MobileBridgeSSHConfig
    ) {
        self.title = title
        self.subtitle = subtitle
        self.transport = transport
        self.serverID = serverID
        self.peerNodeID = peerNodeID
        self.sshConfig = sshConfig
    }

    public func start() {
        stop()
        phase = .connecting

        do {
            try MobileBridgeClient.shared.initializeIfNeeded()
        } catch {
            phase = .failed(error.localizedDescription)
            return
        }

        let payload = MobileTerminalOpenPayload(
            transport: transport,
            ssh: sshConfig,
            peerNodeId: peerNodeID,
            cols: currentCols,
            rows: currentRows,
            term: "xterm-256color"
        )
        guard let reqData = try? JSONEncoder().encode(payload) else {
            phase = .failed("无法编码终端会话参数")
            return
        }
        let reqStr = String(decoding: reqData, as: UTF8.self)
        let newHandle = reqStr.withCString { SMMobile_OpenTerminal($0) }
        self.handle = newHandle

        let coalescer = outputCoalescer
        readerTask = Task.detached(priority: .userInteractive) { [weak self] in
            while !Task.isCancelled {
                var rawBytes: UnsafeMutablePointer<UInt8>?
                var rawLen: Int32 = 0
                var rawMeta: UnsafeMutablePointer<CChar>?

                let kind = SMMobile_ReadTerminal(newHandle, 250, &rawBytes, &rawLen, &rawMeta)
                if kind == 1 {
                    var chunk = Data()
                    if let rawBytes, rawLen > 0 {
                        chunk = Data(bytes: rawBytes, count: Int(rawLen))
                        SMMobile_FreeBytes(UnsafeMutableRawPointer(rawBytes))
                    }
                    if !chunk.isEmpty {
                        if coalescer.enqueue(chunk) {
                            Task { @MainActor [weak self] in
                                self?.flushCoalescedOutput()
                            }
                        }
                    }
                } else if kind == 2 {
                    var metaStr = ""
                    if let rawMeta {
                        metaStr = String(cString: rawMeta)
                        SMMobile_FreeString(rawMeta)
                    }
                    if let meta = try? JSONDecoder().decode(MobileTerminalMetaPayload.self, from: Data(metaStr.utf8)) {
                        let shouldBreak = await MainActor.run { [weak self] () -> Bool in
                            guard let self else { return true }
                            self.flushCoalescedOutput()
                            return self.handleMeta(meta)
                        }
                        if shouldBreak { break }
                    }
                }
            }
        }
    }

    private func flushCoalescedOutput() {
        let batches = outputCoalescer.drain()
        for item in batches where !item.isEmpty {
            deliverOutput(item)
        }
    }

    private func deliverOutput(_ data: Data) {
        if let tv = attachedTerminalView {
            if !bufferedOutput.isEmpty {
                for item in bufferedOutput { tv.feed(item) }
                bufferedOutput.removeAll()
            }
            tv.feed(data)
        } else {
            if bufferedOutput.count < 256 {
                bufferedOutput.append(data)
            }
        }
    }

    public func bindView(_ view: MobileTerminalView) {
        attachedTerminalView = view
        if !bufferedOutput.isEmpty {
            for item in bufferedOutput { view.feed(item) }
            bufferedOutput.removeAll()
        }
    }

    private func handleMeta(_ meta: MobileTerminalMetaPayload) -> Bool {
        switch meta.state {
        case "connected":
            phase = .connected
            return false
        case "prompt":
            if let prompt = meta.prompt {
                phase = .awaitingHostTrust(prompt)
            }
            return false
        case "exited":
            let code = meta.exitCode ?? 0
            if let err = meta.error, !err.isEmpty, code != 0 {
                phase = .failed(err)
            } else {
                phase = .exited(code)
            }
            deliverOutput(Data("\r\n\u{001B}[90m[会话已结束，退出码 \(code)]\u{001B}[0m\r\n".utf8))
            return true
        case "error":
            let msg = meta.error ?? "终端连接失败"
            phase = .failed(msg)
            deliverOutput(Data("\r\n\u{001B}[31m[连接错误] \(msg)\u{001B}[0m\r\n".utf8))
            return true
        default:
            return false
        }
    }

    public func respondHostTrust(approved: Bool) {
        guard case .awaitingHostTrust(let prompt) = phase else { return }
        phase = approved ? .connecting : .failed("已拒绝信任主机指纹")
        MobileBridgeClient.shared.respondToPrompt(promptID: prompt.id, approved: approved)
    }

    public func sendData(_ data: Data) {
        guard handle > 0, !data.isEmpty else { return }
        let h = handle
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            _ = SMMobile_WriteTerminal(h, base, Int32(data.count))
        }
    }

    public func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        currentCols = cols
        currentRows = rows
        if handle > 0 {
            _ = SMMobile_ResizeTerminal(handle, Int32(cols), Int32(rows))
        }
    }

    public func reconnect() {
        attachedTerminalView?.feedText("\r\n\u{001B}[36m[正在重新建立连接...]\u{001B}[0m\r\n")
        start()
    }

    public func stop() {
        readerTask?.cancel()
        readerTask = nil
        outputCoalescer.reset()
        if handle > 0 {
            let h = handle
            handle = 0
            SMMobile_CloseTerminal(h)
        }
    }
}

/// Deterministic UUIDv5 (SHA-1 OID namespace) matching server-alerts for non-UUID node IDs.
enum DeterministicNodeUUID {
    // RFC 4122 NameSpace_OID: 6ba7b812-9dad-11d1-80b4-00c04fd430c8
    private static let oidNamespaceBytes: [UInt8] = [
        0x6b, 0xa7, 0xb8, 0x12, 0x9d, 0xad, 0x11, 0xd1,
        0x80, 0xb4, 0x00, 0xc0, 0x4f, 0xd4, 0x30, 0xc8,
    ]

    static func uuid(forNodeID nodeID: String) -> UUID {
        if let direct = UUID(uuidString: nodeID) {
            return direct
        }
        var input = oidNamespaceBytes
        input.append(contentsOf: ("sshmon-node:" + nodeID).utf8)
        let digest = Array(Insecure.SHA1.hash(data: Data(input)))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // version 5
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
