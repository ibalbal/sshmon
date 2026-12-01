import CryptoKit
import Foundation
import Observation
import SSHMonCore
import SSHMonMobileCore
import SwiftTerm
import UIKit

public enum MobileTerminalFontStore {
    public static let defaultsKey = "ios.terminal.fontSize.v1"
    public static let defaultSize: CGFloat = 13.0

    public static var currentSize: CGFloat {
        let saved = UserDefaults.standard.double(forKey: defaultsKey)
        guard saved >= 9.0, saved <= 24.0 else { return defaultSize }
        return CGFloat(saved)
    }

    public static func save(_ size: CGFloat) {
        let clamped = min(24.0, max(9.0, size))
        UserDefaults.standard.set(Double(clamped), forKey: defaultsKey)
    }
}

@Observable
@MainActor
public final class MobileTerminalSessionController: Identifiable {
    public enum ConnectionPhase: Equatable {
        case connecting
        case awaitingHostTrust(MobilePromptEvent)
        case awaitingInteractivePrompt(MobileSSHPromptItem)
        case connected
        case exited(Int)
        case failed(String)
    }

    private static let closeQueue = DispatchQueue(
        label: "com.sshmon.ios.terminal.close",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public let id: UUID = UUID()
    public var title: String
    public let subtitle: String
    public let transport: MobileChannelTransport
    public let serverID: UUID?
    public let peerNodeID: String?
    public let sshConfig: MobileBridgeSSHConfig

    /// Persistent `MobileTerminalView` owned by the session so switching tabs never recreates the emulator view (U3).
    @ObservationIgnored public let terminalView: MobileTerminalView
    public var attachedTerminalView: MobileTerminalView? { terminalView }

    public private(set) var phase: ConnectionPhase = .connecting
    public var dynamicTitle: String = ""
    public var isScrollLocked: Bool = false
    public var scrolledLinesFromBottom: Int = 0
    public var isCtrlActive: Bool = false
    public var currentCols: Int = 80
    public var currentRows: Int = 24
    public var fontSize: CGFloat = MobileTerminalFontStore.currentSize
    public var pendingMultilinePaste: (text: String, lineCount: Int)?
    public var isAutoReconnectingAfterBackground: Bool = false
    @ObservationIgnored private var hostTrustRejected = false
    @ObservationIgnored private var interactivePromptRejected = false
    @ObservationIgnored private var lastModalDismissedAt: Date?

    /// True only for transport-level drops that are safe to auto-recover after the app returns
    /// to the foreground. Live sessions, still-connecting sessions, explicit shell exits and
    /// user-rejected host keys are never touched.
    public var isDroppedConnection: Bool {
        if case .failed = phase { return !hostTrustRejected && !interactivePromptRejected }
        return false
    }
    @ObservationIgnored public var onFontSizePersisted: (@MainActor (CGFloat) -> Void)?

    private final class ViewDelegateBridge: NSObject, MobileTerminalViewDelegate, @unchecked Sendable {
        weak var owner: MobileTerminalSessionController?

        private func onMain(_ body: @escaping @MainActor (MobileTerminalSessionController) -> Void) {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let owner else { return }
                    body(owner)
                }
            } else {
                DispatchQueue.main.async { [weak owner] in
                    MainActor.assumeIsolated {
                        guard let owner else { return }
                        body(owner)
                    }
                }
            }
        }

        func mobileTerminalSend(source: MobileTerminalView, data: Data) {
            onMain { $0.sendData(data) }
        }

        func mobileTerminalSizeChanged(source: MobileTerminalView, cols: Int, rows: Int) {
            onMain { $0.resize(cols: cols, rows: rows) }
        }

        func mobileTerminalSetTitle(source: MobileTerminalView, title: String) {
            onMain { owner in
                if owner.dynamicTitle != title {
                    owner.dynamicTitle = title
                }
            }
        }

        func mobileTerminalRequestMultilinePaste(source: MobileTerminalView, text: String, lineCount: Int) {
            onMain { $0.pendingMultilinePaste = (text, lineCount) }
        }

        func mobileTerminalScrollStateChanged(source: MobileTerminalView, isScrollLocked: Bool, scrolledLinesFromBottom: Int) {
            onMain { owner in
                if owner.isScrollLocked != isScrollLocked {
                    owner.isScrollLocked = isScrollLocked
                }
                if owner.scrolledLinesFromBottom != scrolledLinesFromBottom {
                    owner.scrolledLinesFromBottom = scrolledLinesFromBottom
                }
            }
        }

        func mobileTerminalCtrlStateChanged(source: MobileTerminalView, isActive: Bool) {
            onMain { owner in
                if owner.isCtrlActive != isActive {
                    owner.isCtrlActive = isActive
                }
            }
        }

        func mobileTerminalFontSizeChanged(source: MobileTerminalView, fontSize: CGFloat) {
            onMain { owner in
                owner.fontSize = fontSize
                MobileTerminalFontStore.save(fontSize)
                owner.onFontSizePersisted?(fontSize)
            }
        }
    }

    @ObservationIgnored private let delegateBridge = ViewDelegateBridge()
    @ObservationIgnored private var handle: Int64 = 0
    @ObservationIgnored private var readerTask: Task<Void, Never>?
    @ObservationIgnored private var promptPollTask: Task<Void, Never>?
    @ObservationIgnored private var inputDispatcher: TerminalInputDispatcher?
    @ObservationIgnored private var outputCoalescer: TerminalOutputCoalescer?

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

        let initialSize = MobileTerminalFontStore.currentSize
        self.fontSize = initialSize
        let view = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        view.setFontSize(initialSize)
        self.terminalView = view
        self.delegateBridge.owner = self
        view.mobileDelegate = self.delegateBridge
    }

    public func applySharedFontSize(_ size: CGFloat) {
        fontSize = size
        if abs(terminalView.fontSize - size) >= 0.25 {
            terminalView.setFontSize(size)
        }
    }

    public func start() {
        stop()
        hostTrustRejected = false
        interactivePromptRejected = false
        phase = .connecting

        do {
            try MobileBridgeClient.shared.initializeIfNeeded()
        } catch {
            phase = .failed(error.localizedDescription)
            return
        }

        let promptSID = transport == .meshPeer
            ? nil
            : "ios-term-\(id.uuidString.lowercased())-\(UUID().uuidString.prefix(8))"
        var resolvedSSH = sshConfig
        resolvedSSH.promptSessionId = promptSID

        let payload = MobileTerminalOpenPayload(
            transport: transport,
            ssh: resolvedSSH,
            peerNodeId: peerNodeID,
            isPeerSelfHost: transport == .meshPeer ? true : nil,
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
        self.inputDispatcher = TerminalInputDispatcher(
            label: "com.sshmon.ios.terminal.io.\(newHandle)",
            qos: .userInteractive,
            writeHandler: { bytes in
                bytes.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    _ = SMMobile_WriteTerminal(newHandle, base, Int32(buf.count))
                }
            },
            resizeHandler: { cols, rows in
                _ = SMMobile_ResizeTerminal(newHandle, Int32(cols), Int32(rows))
            }
        )

        if let promptSID {
            startPromptPolling(sessionID: promptSID)
        }

        let coalescer = TerminalOutputCoalescer(
            maxBatchBytes: 65_536,
            timeSliceNanoseconds: TerminalOutputCoalescer.defaultTimeSliceNanoseconds,
            highWaterBytes: 1_048_576,
            deliveryQueue: .main
        )
        coalescer.setBatchHandler { [weak self] batch in
            MainActor.assumeIsolated {
                guard let self, self.handle == newHandle, !batch.isEmpty else { return }
                self.terminalView.feed(Data(batch))
            }
        }
        self.outputCoalescer = coalescer

        readerTask = Task.detached(priority: .userInteractive) { [weak self] in
            while !Task.isCancelled {
                var rawBytes: UnsafeMutablePointer<UInt8>?
                var rawLen: Int32 = 0
                var rawMeta: UnsafeMutablePointer<CChar>?

                let kind = SMMobile_ReadTerminal(newHandle, 250, &rawBytes, &rawLen, &rawMeta)
                if kind == 1 {
                    var chunk: [UInt8] = []
                    if let rawBytes, rawLen > 0 {
                        chunk = Array(UnsafeBufferPointer(start: rawBytes, count: Int(rawLen)))
                        SMMobile_FreeBytes(UnsafeMutableRawPointer(rawBytes))
                    }
                    if !chunk.isEmpty {
                        coalescer.enqueue(chunk)
                    }
                } else if kind == 2 {
                    var metaStr = ""
                    if let rawMeta {
                        metaStr = String(cString: rawMeta)
                        SMMobile_FreeString(rawMeta)
                    }
                    if let meta = try? JSONDecoder().decode(MobileTerminalMetaPayload.self, from: Data(metaStr.utf8)) {
                        let shouldBreak = await MainActor.run { [weak self] () -> Bool in
                            guard let self, self.handle == newHandle else { return true }
                            coalescer.flushSynchronously()
                            return self.handleMeta(meta)
                        }
                        if shouldBreak { break }
                    }
                }
            }
        }
    }

    private func handleMeta(_ meta: MobileTerminalMetaPayload) -> Bool {
        switch meta.state {
        case "connected":
            stopPromptPolling()
            phase = .connected
            isAutoReconnectingAfterBackground = false
            return false
        case "prompt":
            if let prompt = meta.prompt {
                phase = .awaitingHostTrust(prompt)
            }
            return false
        case "exited":
            stopPromptPolling()
            inputDispatcher?.invalidate()
            inputDispatcher = nil
            let code = meta.exitCode ?? 0
            if let err = meta.error, !err.isEmpty, code != 0 {
                phase = .failed(err)
            } else {
                phase = .exited(code)
            }
            terminalView.feed(Data("\r\n\u{001B}[90m[会话已结束，退出码 \(code)]\u{001B}[0m\r\n".utf8))
            return true
        case "error":
            stopPromptPolling()
            inputDispatcher?.invalidate()
            inputDispatcher = nil
            let msg = meta.error ?? "终端连接失败"
            phase = .failed(msg)
            terminalView.feed(Data("\r\n\u{001B}[31m[连接错误] \(msg)\u{001B}[0m\r\n".utf8))
            return true
        default:
            return false
        }
    }

    public func respondHostTrust(approved: Bool) {
        guard case .awaitingHostTrust(let prompt) = phase else { return }
        hostTrustRejected = !approved
        lastModalDismissedAt = Date()
        phase = approved ? .connecting : .failed("已拒绝信任主机指纹")
        MobileBridgeClient.shared.respondToPrompt(promptID: prompt.id, approved: approved)
    }

    public func respondInteractivePrompt(accepted: Bool, secret: String = "", remember: Bool = false) {
        guard case .awaitingInteractivePrompt(let prompt) = phase else { return }
        interactivePromptRejected = !accepted
        lastModalDismissedAt = Date()
        phase = accepted ? .connecting : .failed("已取消交互式验证")
        let pid = prompt.promptId
        Task { try? await MobileBridgeClient.shared.respondSSHPrompt(promptID: pid, accepted: accepted, secret: secret, remember: remember) }
    }

    private func startPromptPolling(sessionID: String) {
        stopPromptPolling()
        promptPollTask = MobileBridgeClient.shared.makeSSHPromptPollingTask(
            sessionID: sessionID,
            lastDismissedAt: { [weak self] in self?.lastModalDismissedAt },
            onPrompt: { [weak self] item in self?.phase = .awaitingInteractivePrompt(item) }
        )
    }

    private func stopPromptPolling() {
        promptPollTask?.cancel()
        promptPollTask = nil
    }

    public func sendData(_ data: Data) {
        guard handle > 0, !data.isEmpty else { return }
        _ = inputDispatcher?.enqueueWrite(data)
    }

    public func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        currentCols = cols
        currentRows = rows
        if handle > 0 {
            _ = inputDispatcher?.enqueueResize(cols: cols, rows: rows)
        }
    }

    public func reconnect() {
        terminalView.feedText("\r\n\u{001B}[36m[正在重新建立连接...]\u{001B}[0m\r\n")
        start()
    }

    public func stop() {
        if case .awaitingInteractivePrompt(let pending) = phase {
            let pid = pending.promptId
            Task {
                try? await MobileBridgeClient.shared.respondSSHPrompt(promptID: pid, accepted: false)
            }
        }
        stopPromptPolling()
        inputDispatcher?.invalidate()
        inputDispatcher = nil
        readerTask?.cancel()
        readerTask = nil
        outputCoalescer?.invalidate()
        outputCoalescer = nil
        if handle > 0 {
            let h = handle
            handle = 0
            Self.closeQueue.async {
                SMMobile_CloseTerminal(h)
            }
        }
    }

    #if DEBUG
    public static func makePreviewSession(
        title: String,
        subtitle: String = "deploy@prod-01:22",
        phase: ConnectionPhase = .connected,
        cols: Int = 120,
        rows: Int = 40,
        sampleOutput: String? = nil
    ) -> MobileTerminalSessionController {
        let cfg = MobileBridgeSSHConfig(
            identifier: UUID().uuidString,
            host: title,
            port: 22,
            timeoutSeconds: 20,
            transport: .direct,
            auth: MobileBridgeSSHAuth(method: "password", username: "deploy"),
            jump: nil,
            peerNodeId: nil
        )
        let ctrl = MobileTerminalSessionController(
            title: title,
            subtitle: subtitle,
            transport: .direct,
            serverID: nil,
            peerNodeID: nil,
            sshConfig: cfg
        )
        ctrl.phase = phase
        ctrl.currentCols = cols
        ctrl.currentRows = rows
        if let sampleOutput, !sampleOutput.isEmpty {
            ctrl.terminalView.feedText(sampleOutput)
        }
        return ctrl
    }
    #endif
}

/// Deterministic UUIDv5 (SHA-1 OID namespace) matching server-alerts for non-UUID node IDs.
enum DeterministicNodeUUID {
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
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
