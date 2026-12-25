import Foundation
import SSHMonCore

/// Demo preview scenarios routed through the production `TerminalSessionCore` pipeline without
/// ever invoking `terminal.feed` directly or spawning any local shell process (P2-05C §2.2, §3.2).
enum DemoTerminalScenario: Equatable, Sendable {
    case remotePreview(hostDisplayName: String, initialDirectory: String = "~")
    case localPreview(directory: String = "~", launchCommand: String? = nil)
    case custom(sessionID: String = "demo-\(UUID().uuidString)", initialOutput: String, promptPrefix: String = "$ ")
}

/// Hosting resolver for Demo sessions: always returns `.unknown` so `TerminalSessionCore` never
/// establishes persistence eligibility or writes Demo checkpoints to disk (P2-00 §13.9.1).
struct DemoTerminalHostingResolver: TerminalHostingResolver {
    func hosting(for attachment: AirTTYTerminalAttachedInfo) -> TerminalHosting {
        _ = attachment
        return .unknown
    }
}

/// Production-pipeline `TerminalPTYTransport` for macOS Demo remote and local previews.
///
/// Guarantees:
/// - Runs 100% through `TerminalPTYTransport` → `TerminalOutputCoalescer` → `TerminalSessionCore`
///   `parserQueue` → `TerminalStateGuard` → shared Metal `TerminalRenderSurface` (zero `terminal.feed`).
/// - Emits the canonical `P2-00` §2 event sequence on `.new`:
///   `.attached` → `.controlChanged(.controller)` → `.replayEnded(at: 0)` → initial `.output(.live)`.
/// - Rejects `.restore(_:)` with `.ended(exitCode: nil, error: .sessionNotFound)` (never opens a fake shell).
/// - Enforces strictly contiguous stream offsets and `<= 64 KiB` output segment chunking on all live output.
/// - Single demand-driven consumer via `AsyncStream(unfolding:onCancel:)` with no unbounded stream buffer.
actor DemoTerminalPTYTransport: TerminalPTYTransport {
    static let maxSegmentBytes = 64 * 1024

    private static let shellGeneration: UInt64 = 1
    private static let bracketedPasteStart = Data("\u{1b}[200~".utf8)
    private static let bracketedPasteEnd = Data("\u{1b}[201~".utf8)

    private let sessionID: String
    private let initialOutput: Data
    private let promptSequence: Data
    private let observedAt: Date

    private var queue: [AirTTYTerminalEvent] = []
    private var consumer: CheckedContinuation<AirTTYTerminalEvent?, Never>?
    private var started = false
    private var ended = false
    private var finished = false
    private var nextOffset: UInt64 = 0
    private var currentSize: TerminalSize = TerminalSize(cols: 80, rows: 24)

    nonisolated var events: AsyncStream<AirTTYTerminalEvent> {
        AsyncStream(
            unfolding: { await self.nextEvent() },
            onCancel: { Task { await self.finishStream() } }
        )
    }

    init(
        scenario: DemoTerminalScenario,
        initialSize: TerminalSize = TerminalSize(cols: 80, rows: 24),
        now: Date = Date()
    ) {
        self.currentSize = TerminalSize(cols: max(2, initialSize.cols), rows: max(1, initialSize.rows))
        self.observedAt = now
        switch scenario {
        case .remotePreview(let hostDisplayName, let initialDirectory):
            let host = Self.sanitizeInlineText(hostDisplayName, fallback: "demo-host")
            let dir = Self.sanitizeInlineText(initialDirectory, fallback: "~")
            let prompt = "\u{1b}]133;A\u{07}deploy\u{1b}[38;2;154;201;169m@\(host)\u{1b}[0m:\u{1b}[38;2;139;172;196m\(dir)\u{1b}[0m$ \u{1b}]133;B\u{07}"
            let banner = """
            \u{1b}[90mDEMO · 终端外观预览，未连接服务器\u{1b}[0m\r
            \r
            \u{1b}]133;A\u{07}deploy\u{1b}[38;2;154;201;169m@\(host)\u{1b}[0m:\u{1b}[38;2;139;172;196m~\u{1b}[0m$ \u{1b}]133;B\u{07}uptime\r
            \u{1b}]133;C\u{07} 14:42:08 up 12 days, 3:21, load average: 0.84, 0.72, 0.65\r
            \u{1b}]133;D;0\u{07}\r
            \u{1b}]133;A\u{07}deploy\u{1b}[38;2;154;201;169m@\(host)\u{1b}[0m:~$ \u{1b}]133;B\u{07}docker ps\r
            \u{1b}]133;C\u{07}CONTAINER ID   IMAGE         STATUS       NAMES\r
            9e2b6a71c3f0   node:22       Up 3 days    api-server\r
            42c8d6ab09e1   postgres:16   Up 12 days   postgres\r
            7a13b924de08   redis:7       Up 3 days    redis\r
            \u{1b}]133;D;0\u{07}\r
            \(prompt)
            """
            self.sessionID = "demo-remote-\(UUID().uuidString)"
            self.initialOutput = Data(banner.utf8)
            self.promptSequence = Data("\u{1b}]133;D;0\u{07}\r\n\(prompt)".utf8)

        case .localPreview(let directory, let launchCommand):
            let dir = Self.sanitizeInlineText(directory, fallback: "~")
            let cmd = Self.sanitizeInlineText(launchCommand ?? "zsh -l", fallback: "zsh -l")
            let prompt = "\u{1b}]133;A\u{07}airtty@this-mac:\(dir)% \u{1b}]133;B\u{07}"
            let banner = "\u{1b}[2m[AirTTY Demo] This Mac 本地终端预览（\(dir) · \(cmd)）— 演示模式不执行真实 Shell。\u{1b}[0m\r\n\(prompt)"
            self.sessionID = "demo-local-\(UUID().uuidString)"
            self.initialOutput = Data(banner.utf8)
            self.promptSequence = Data("\u{1b}]133;D;0\u{07}\r\n\(prompt)".utf8)

        case .custom(let sessionID, let initialOutput, let promptPrefix):
            self.sessionID = sessionID.isEmpty ? "demo-\(UUID().uuidString)" : sessionID
            self.initialOutput = Data(initialOutput.utf8)
            self.promptSequence = Data("\r\n\(promptPrefix)".utf8)
        }
    }

    @discardableResult
    func start(
        _ intent: AirTTYTerminalOpenIntent,
        permit: AirTTYTerminalStartPermit
    ) async -> AirTTYTerminalStartResult {
        _ = permit
        guard !started else { return .alreadyStarted }
        guard !finished, !ended, !Task.isCancelled else { return .revoked }
        started = true

        switch intent {
        case .new:
            let route = AirTTYRoute(
                kind: .local,
                engine: nil,
                via: nil,
                rttMs: 0,
                bypassTUN: false,
                interface: nil,
                peerService: nil,
                observedAt: observedAt
            )
            let info = AirTTYTerminalAttachedInfo(
                sessionID: sessionID,
                ptySessionID: nil,
                route: route,
                resumed: false,
                replayFrom: 0,
                replayUntil: 0,
                shellGeneration: Self.shellGeneration,
                replacedSession: false,
                accessScope: nil
            )
            let control = AirTTYPTYControlState(
                role: .controller,
                writeMode: "exclusive",
                controllerDeviceName: nil,
                controlLease: nil
            )
            enqueue(.attached(info))
            enqueue(.controlChanged(control))
            enqueue(.replayEnded(at: 0))
            enqueue(.outputSize(cols: currentSize.cols, rows: currentSize.rows, atOffset: 0))
            if !initialOutput.isEmpty {
                enqueueLiveOutput(initialOutput)
            }

        case .restore:
            let notFound = AirTTYConnError(
                code: .sessionNotFound,
                message: "Demo session has no hosted PTY to restore",
                retryable: false,
                stage: .channel
            )
            enqueueTerminal(.ended(exitCode: nil, error: notFound))
        }
        return .started
    }

    func write(_ data: Data, token: TerminalWriteToken) async {
        _ = acceptWrite(data, forSessionID: nil, token: token)
    }

    func writeImmediately(
        _ data: Data,
        forSessionID sessionID: String,
        token: TerminalWriteToken
    ) async throws -> Bool {
        acceptWrite(data, forSessionID: sessionID, token: token)
    }

    func claimControl(
        forSessionID sessionID: String,
        expectedGeneration: UInt64,
        expectedReplayLeg: UInt64,
        expectedArbitrationEpoch: UInt64,
        size: TerminalSize,
        isCurrent: @escaping @Sendable () -> Bool
    ) async throws -> Bool {
        _ = (expectedReplayLeg, expectedArbitrationEpoch)
        guard started, !ended, !finished, isCurrent(),
              sessionID == self.sessionID, expectedGeneration == Self.shellGeneration else { return false }
        let changed = (currentSize != size)
        currentSize = size
        if changed {
            enqueue(.outputSize(cols: size.cols, rows: size.rows, atOffset: nextOffset))
        }
        return true
    }

    @discardableResult
    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool {
        guard started, !ended, !finished, token.isCurrent() else { return false }
        let changed = (currentSize != size)
        currentSize = size
        if changed {
            enqueue(.outputSize(cols: size.cols, rows: size.rows, atOffset: nextOffset))
        }
        return true
    }

    /// Intentional no-op: Demo sessions are local previews and Demo session UI never provides
    /// a "重新连接" (Reconnect) action; this UI invariant is guaranteed by `05C-D`.
    func reconnectNow() async {}

    func detach() async {
        enqueueTerminal(.ended(exitCode: nil, error: nil))
    }

    func close() async {
        enqueueTerminal(.ended(exitCode: 0, error: nil))
    }

    // MARK: - Private Stream & Echo Mechanics

    private func acceptWrite(_ data: Data, forSessionID targetSessionID: String?, token: TerminalWriteToken) -> Bool {
        guard started, !ended, !finished, !data.isEmpty else { return false }
        let sessionMatches = (targetSessionID == nil || targetSessionID == sessionID)
        let generationMatches = (token.generation == nil || token.generation == Self.shellGeneration)
        guard sessionMatches, generationMatches else {
            enqueue(.input(.discarded(bytes: data.count)))
            return false
        }
        let echoed = makeEchoPayload(for: data)
        if !echoed.isEmpty {
            enqueueLiveOutput(echoed)
        }
        return true
    }

    private func makeEchoPayload(for raw: Data) -> Data {
        let stripped = stripBracketedPasteWrappers(from: raw)
        var out = Data()
        out.reserveCapacity(stripped.count + 16)
        for byte in stripped {
            switch byte {
            case 0x03: // Ctrl-C
                out.append(contentsOf: "^C".utf8)
                out.append(promptSequence)
            case 0x0C: // Ctrl-L (screen redraw after clearScrollback)
                out.append(contentsOf: "\u{1b}[2J\u{1b}[H".utf8)
                out.append(promptSequence)
            case 0x0D, 0x0A: // Enter
                out.append(promptSequence)
            case 0x7F, 0x08: // Backspace
                out.append(contentsOf: [0x08, 0x20, 0x08])
            default:
                out.append(byte)
            }
        }
        return out
    }

    private func stripBracketedPasteWrappers(from data: Data) -> Data {
        var result = data
        if result.starts(with: Self.bracketedPasteStart) {
            result.removeFirst(Self.bracketedPasteStart.count)
        }
        if result.count >= Self.bracketedPasteEnd.count,
           result.suffix(Self.bracketedPasteEnd.count) == Self.bracketedPasteEnd {
            result.removeLast(Self.bracketedPasteEnd.count)
        }
        return result
    }

    private func enqueueLiveOutput(_ bytes: Data) {
        var cursor = bytes.startIndex
        while cursor < bytes.endIndex {
            let end = bytes.index(cursor, offsetBy: Self.maxSegmentBytes, limitedBy: bytes.endIndex) ?? bytes.endIndex
            let slice = Data(bytes[cursor..<end])
            let lower = nextOffset
            let upper = lower + UInt64(slice.count)
            nextOffset = upper
            enqueue(.output(AirTTYTerminalOutput(
                bytes: slice,
                kind: .live,
                offsets: lower..<upper,
                shellGeneration: Self.shellGeneration
            )))
            cursor = end
        }
    }

    private func enqueue(_ event: AirTTYTerminalEvent) {
        guard !ended, !finished else { return }
        queue.append(event)
        deliverIfReady()
    }

    private func enqueueTerminal(_ event: AirTTYTerminalEvent) {
        guard !ended, !finished else { return }
        ended = true
        queue.append(event)
        deliverIfReady()
    }

    private func nextEvent() async -> AirTTYTerminalEvent? {
        guard !finished, !Task.isCancelled else { return nil }
        if !queue.isEmpty {
            let event = queue.removeFirst()
            if case .ended = event {
                finished = true
            }
            return event
        }
        return await withCheckedContinuation { continuation in
            precondition(consumer == nil, "DemoTerminalPTYTransport supports a single event consumer")
            consumer = continuation
            deliverIfReady()
        }
    }

    private func deliverIfReady() {
        guard let consumer, !queue.isEmpty else { return }
        self.consumer = nil
        let event = queue.removeFirst()
        if case .ended = event {
            finished = true
        }
        consumer.resume(returning: event)
    }

    private func finishStream() {
        finished = true
        ended = true
        queue.removeAll()
        consumer?.resume(returning: nil)
        consumer = nil
    }

    private static func sanitizeInlineText(_ raw: String, fallback: String) -> String {
        let filtered = String(raw.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F && !(0x80...0x9F).contains(scalar.value)
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        return filtered.isEmpty ? fallback : filtered
    }
}
