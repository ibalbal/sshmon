import Foundation
import Observation
import SSHMonCore
import SSHMonMobileCore
import SwiftTerm
import UIKit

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

    /// Persistent `MobileTerminalView` owned by the session so switching tabs/splits never recreates the emulator view.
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
    public var pendingMultilinePaste: PendingMultilinePasteItem?
    public var isAutoReconnectingAfterBackground: Bool = false

    // MARK: - 12h Persistent PTY Reattach & Live Link State
    public private(set) var ptySessionID: String = ""
    public private(set) var receivedBytes: UInt64 = 0
    public private(set) var isResumedPersistentPTY: Bool = false
    public private(set) var activeLinkType: String? // "direct" | "relay"
    public private(set) var isSuspendedDetachedPTY: Bool = false

    // MARK: - AI CLI Activity, Search, Snapshot & Drawer Triggers
    public internal(set) var aiActivityState: MobileTerminalActivityState = .idle
    public internal(set) var detectedLocalhostPort: Int?
    public var isSearchBarVisible: Bool = false
    public var isShowingSnapshotSheet: Bool = false
    public var isShowingSnippetsSheet: Bool = false
    public var pendingParameterSnippet: MobileSnippetEntry?
    public var isShowingSFTPSheet: Bool = false
    public var requestedSFTPInitialPath: String?
    public var isShowingPortForwardSheet: Bool = false
    public var requestedPortForwardPort: Int?

    @ObservationIgnored private var hostTrustRejected = false
    @ObservationIgnored private var interactivePromptRejected = false
    @ObservationIgnored private var lastModalDismissedAt: Date?
    @ObservationIgnored var lastViewportProbeUptime: TimeInterval = 0

    @ObservationIgnored public var onFontSizePersisted: (@MainActor (CGFloat) -> Void)?
    @ObservationIgnored public var onShortcutAction: (@MainActor (MobileTerminalShortcutAction) -> Void)?
    @ObservationIgnored public var onBroadcastInputData: (@MainActor (MobileTerminalSessionController, Data) -> Void)?
    @ObservationIgnored public var onPhaseOrActivityChanged: (@MainActor () -> Void)?

    public var linkDisplayBadge: String? {
        switch activeLinkType?.lowercased() {
        case "direct": return "P2P 直连"
        case "relay": return "中继"
        default: return nil
        }
    }

    public var hasLiveOrConnectingTransport: Bool {
        switch phase {
        case .connecting, .connected, .awaitingHostTrust, .awaitingInteractivePrompt:
            return !isSuspendedDetachedPTY
        case .exited, .failed:
            return false
        }
    }

    public var isExplicitlyExited: Bool {
        if case .exited = phase { return true }
        return false
    }

    public var isDroppedConnection: Bool {
        if case .failed = phase { return !hostTrustRejected && !interactivePromptRejected }
        return false
    }

    @ObservationIgnored private let delegateBridge = SessionViewDelegateBridge()
    @ObservationIgnored private var handle: Int64 = 0
    @ObservationIgnored private var readerTask: Task<Void, Never>?
    @ObservationIgnored private var promptPollTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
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
        if transport == .meshPeer {
            self.ptySessionID = "mpty-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
        }

        let initialSize = MobileTerminalFontStore.currentSize
        self.fontSize = initialSize
        let view = MobileTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        view.setFontSize(initialSize)
        self.terminalView = view
        self.delegateBridge.owner = self
        view.mobileDelegate = self.delegateBridge
        syncToolbarSnippets()
    }

    public func syncToolbarSnippets() {
        guard let bar = terminalView.accessoryToolbar else { return }
        bar.customSnippets = MobileSnippetVault.shared.toolbarItems
        bar.onSelectCustomSnippet = { [weak self] item in
            guard let self else { return }
            let entry = MobileSnippetVault.shared.snippets.first(where: { $0.id.uuidString == item.id })
            if let entry, entry.requiresVariableInput {
                self.pendingParameterSnippet = entry
                self.isShowingSnippetsSheet = true
            } else {
                self.sendCommandText(item.command, executeImmediately: entry?.autoExecute ?? true)
            }
        }
    }

    public func sendCommandText(_ text: String, executeImmediately: Bool) {
        let payload = executeImmediately ? (text + "\r") : text
        let bytes = Array(payload.utf8)
        terminalView.sendBytes(bytes)
    }

    public func applySharedFontSize(_ size: CGFloat) {
        fontSize = size
        if abs(terminalView.fontSize - size) >= 0.25 {
            terminalView.setFontSize(size)
        }
    }

    // MARK: - Start, 12h Persistent PTY Reattach & Detach

    public func start() {
        stop(terminateRemotePTY: false)
        if case .exited = phase {
            // Fresh launch after explicit remote shell exit: mint a fresh session ID & reset byte counter
            if transport == .meshPeer {
                ptySessionID = "mpty-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
            }
            receivedBytes = 0
            isResumedPersistentPTY = false
        }

        hostTrustRejected = false
        interactivePromptRejected = false
        isSuspendedDetachedPTY = false
        phase = .connecting
        onPhaseOrActivityChanged?()

        do {
            try MobileBridgeClient.shared.initializeIfNeeded()
        } catch {
            phase = .failed(error.localizedDescription)
            onPhaseOrActivityChanged?()
            return
        }

        let promptSID = transport == .meshPeer
            ? nil
            : "ios-term-\(id.uuidString.lowercased())-\(UUID().uuidString.prefix(8))"
        var resolvedSSH = sshConfig
        resolvedSSH.promptSessionId = promptSID

        let persistentSID = (transport == .meshPeer && !ptySessionID.isEmpty) ? ptySessionID : nil
        let payload = MobileTerminalOpenPayload(
            transport: transport,
            ssh: resolvedSSH,
            peerNodeId: peerNodeID,
            isPeerSelfHost: transport == .meshPeer ? true : nil,
            ptySessionId: persistentSID,
            sessionId: persistentSID,
            receivedBytes: transport == .meshPeer ? receivedBytes : nil,
            cols: currentCols,
            rows: currentRows,
            term: "xterm-256color"
        )
        guard let reqData = try? JSONEncoder().encode(payload) else {
            phase = .failed("无法编码终端会话参数")
            onPhaseOrActivityChanged?()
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
                if self.transport == .meshPeer {
                    self.receivedBytes &+= UInt64(batch.count)
                }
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

    @discardableResult
    func handleMeta(_ meta: MobileTerminalMetaPayload) -> Bool {
        let sessionChanged: Bool
        if let sid = meta.ptySessionId, !sid.isEmpty {
            sessionChanged = !ptySessionID.isEmpty && sid != ptySessionID
            ptySessionID = sid
        } else {
            sessionChanged = false
        }
        if meta.resumed == false || sessionChanged {
            receivedBytes = meta.receivedBytes ?? 0
        } else if let bytes = meta.receivedBytes, bytes >= receivedBytes {
            receivedBytes = bytes
        }
        if let lt = meta.linkType, !lt.isEmpty {
            activeLinkType = lt
        }
        if let resumed = meta.resumed {
            isResumedPersistentPTY = resumed
        }

        switch meta.state {
        case "connected":
            stopPromptPolling()
            phase = .connected
            isAutoReconnectingAfterBackground = false
            isSuspendedDetachedPTY = false
            onPhaseOrActivityChanged?()
            return false
        case "link_changed":
            // Live Direct <-> Relay upgrade notification from `TerminalSession.SetOnLinkChange`!
            onPhaseOrActivityChanged?()
            return false
        case "prompt":
            if let prompt = meta.prompt {
                phase = .awaitingHostTrust(prompt)
                onPhaseOrActivityChanged?()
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
            onPhaseOrActivityChanged?()
            return true
        case "error":
            stopPromptPolling()
            inputDispatcher?.invalidate()
            inputDispatcher = nil
            let msg = meta.error ?? "终端连接失败"
            phase = .failed(msg)
            terminalView.feed(Data("\r\n\u{001B}[31m[连接错误] \(msg)\u{001B}[0m\r\n".utf8))
            onPhaseOrActivityChanged?()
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

    /// Detaches the local `PEER_PTY` stream without killing the remote 12-hour `managedPTYSession`.
    public func detachPreservingRemotePTY() async {
        guard transport == .meshPeer, handle > 0 else { return }
        let currentHandle = handle
        let detached = await MobileBridgeClient.shared.detachTerminal(handle: currentHandle)
        if let sid = detached.ptySessionID, !sid.isEmpty {
            ptySessionID = sid
        }
        if let bytes = detached.receivedBytes, bytes >= receivedBytes {
            receivedBytes = bytes
        }
        isSuspendedDetachedPTY = true
        stop(terminateRemotePTY: false)
    }

    public func reconnect() {
        guard reconnectTask == nil else { return }
        if transport == .meshPeer && handle > 0 {
            let oldHandle = handle
            handle = 0
            stopPromptPolling()
            inputDispatcher?.invalidate()
            inputDispatcher = nil
            readerTask?.cancel()
            readerTask = nil
            outputCoalescer?.invalidate()
            outputCoalescer = nil
            phase = .connecting
            onPhaseOrActivityChanged?()

            reconnectTask = Task { @MainActor [weak self] in
                defer { self?.reconnectTask = nil }
                let detached = await MobileBridgeClient.shared.detachTerminal(handle: oldHandle)
                Self.closeQueue.async { SMMobile_CloseTerminal(oldHandle) }
                guard !Task.isCancelled, let self else { return }
                if let sid = detached.ptySessionID, !sid.isEmpty { self.ptySessionID = sid }
                if let bytes = detached.receivedBytes, bytes >= self.receivedBytes { self.receivedBytes = bytes }
                self.terminalView.resetModesPreservingHistory()
                self.terminalView.feedText("\r\n\u{001B}[36m[正在恢复 12h 持久会话连接…]\u{001B}[0m\r\n")
                self.start()
            }
            return
        }
        terminalView.resetModesPreservingHistory()
        terminalView.feedText("\r\n\u{001B}[36m[正在重新建立连接…]\u{001B}[0m\r\n")
        start()
    }

    public func stop(terminateRemotePTY: Bool = true) {
        if terminateRemotePTY {
            reconnectTask?.cancel()
            reconnectTask = nil
        }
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
            let isPeer = (transport == .meshPeer)
            Self.closeQueue.async {
                if isPeer && !terminateRemotePTY {
                    let req = #"{"action":"detachTerminal","handle":\#(h)}"#
                    if let ptr = req.withCString({ SMMobile_MeshCall($0) }) {
                        SMMobile_FreeString(ptr)
                    }
                }
                SMMobile_CloseTerminal(h)
            }
        }
    }

    #if DEBUG
    func setPreviewDimensionsAndPhase(phase: ConnectionPhase, cols: Int, rows: Int) {
        self.phase = phase
        self.currentCols = cols
        self.currentRows = rows
    }
    #endif
}
