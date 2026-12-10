import Foundation
import SSHMonCore

/// Binds one terminal pane to a PTY attachment. The service owns routing and reconnect policy.
@MainActor
final class TerminalConnectionDriver {
    private enum Input: Sendable {
        case bytes(Data)
        case size(TerminalSize)
    }

    private struct Opening {
        let target: AirTTYTarget
        let size: TerminalSize
        let focusOnConnect: Bool
    }

    private enum OpenSignal: Sendable {
        case open
        case tryNow
        case linkReady(UInt64)
    }

    let service: (any ConnectionService)?
    private(set) var generation = UUID()
    private(set) var handle: (any PTYHandle)?

    private var openTask: Task<Void, Never>?
    private var outputTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    private var inputTask: Task<Void, Never>?
    private var inputs: AsyncStream<Input>.Continuation?
    private var closeTask: Task<Void, Never>?
    private var daemonLinkTask: Task<Void, Never>?
    private var daemonLink: AirTTYDaemonLink = .down
    private var readyVersion: UInt64 = 0
    private var openSignals: AsyncStream<OpenSignal>.Continuation?

    init(service: (any ConnectionService)?) {
        self.service = service
    }

    deinit {
        openTask?.cancel()
        daemonLinkTask?.cancel()
        outputTask?.cancel()
        stateTask?.cancel()
        noticeTask?.cancel()
        inputTask?.cancel()
        inputs?.finish()
        if let handle { Task { await handle.close() } }
    }

    func open(
        _ target: AirTTYTarget,
        size: TerminalSize,
        for session: SSHTerminalSession,
        focusOnConnect: Bool,
        replacing previous: (any PTYHandle)?
    ) {
        generation = UUID()
        openTask?.cancel()
        daemonLinkTask?.cancel()
        daemonLinkTask = nil
        stateTask?.cancel()
        startOpening(
            Opening(target: target, size: size, focusOnConnect: focusOnConnect),
            for: session, replacing: previous, failedReadyVersion: nil
        )
    }

    private func startOpening(
        _ opening: Opening,
        for session: SSHTerminalSession,
        replacing previous: (any PTYHandle)?,
        failedReadyVersion: UInt64?
    ) {
        guard let service else {
            session.finishConnection(error: AirTTYConnError(
                code: .routeUnavailable, message: AppLanguageStore.shared.tr("终端连接失败")
            ))
            return
        }

        let generation = self.generation
        let previousOutput = outputTask
        let previousNotices = noticeTask
        let previousClose = closeTask
        let (signals, sendSignal) = AsyncStream<OpenSignal>.makeStream(bufferingPolicy: .bufferingNewest(1))
        openSignals = sendSignal
        openTask = Task { [weak self, weak session] in
            defer {
                sendSignal.finish()
                if self?.generation == generation {
                    self?.openSignals = nil
                    self?.openTask = nil
                }
            }
            await previousClose?.value
            guard !Task.isCancelled, self?.generation == generation else { return }
            await self?.observeDaemonLink(service.events, generation: generation)

            var lastAttemptedVersion = failedReadyVersion
            if let failedReadyVersion {
                if let self, case .up = self.daemonLink, self.readyVersion != failedReadyVersion {
                    sendSignal.yield(.linkReady(self.readyVersion))
                }
            } else {
                sendSignal.yield(.open)
            }

            var pendingDetach = previous
            var resume: AirTTYPTYResume?
            var reportsNewSession = failedReadyVersion != nil && previous != nil

            for await signal in signals {
                guard !Task.isCancelled, self?.generation == generation, let session else { return }
                if case .linkReady(let version) = signal {
                    guard let self, case .up = self.daemonLink,
                          version == self.readyVersion, version != lastAttemptedVersion else { continue }
                }
                if let old = pendingDetach {
                    pendingDetach = nil
                    if let id = old.ptySessionID {
                        resume = AirTTYPTYResume(ptySessionID: id, resumeOffset: await old.detach())
                    } else {
                        await old.close()
                    }
                    await previousOutput?.value
                }
                guard !Task.isCancelled, self?.generation == generation, let attemptedVersion = self?.readyVersion else { return }
                // Remember which ready event this attempt used even if SSE recovers while it is opening.
                lastAttemptedVersion = attemptedVersion

                do {
                    let size = session.status == .daemonRestarting ? session.currentPTYSize : opening.size
                    let next = try await service.openPTY(
                        opening.target, size: size, term: "xterm-256color", resume: resume
                    )
                    await previousNotices?.value
                    guard !Task.isCancelled, let self, self.generation == generation else {
                        await next.close()
                        return
                    }
                    if reportsNewSession && (resume == nil || !next.resumed || next.ptySessionID != resume?.ptySessionID) {
                        session.reportReplacementShell()
                    }
                    if session.status == .daemonRestarting { session.status = .connecting }
                    self.bind(next, to: session, opening: opening, events: service.events, readyVersion: attemptedVersion)
                    return
                } catch let error as AirTTYConnError where error.code == .sessionNotFound && resume != nil {
                    guard !Task.isCancelled, self?.generation == generation else { return }
                    resume = nil
                    session.terminal.acceptsShellInput = false
                    reportsNewSession = true
                    sendSignal.yield(.open)
                } catch let error as AirTTYConnError where error.code == .daemonUnavailable {
                    guard !Task.isCancelled, self?.generation == generation else { return }
                    reportsNewSession = previous != nil
                    session.beginDaemonRestart()
                    if case .tryNow = signal { session.reportReconnectFailure(error) }
                } catch {
                    guard !Task.isCancelled, self?.generation == generation else { return }
                    await previous?.close()
                    await previousNotices?.value
                    guard !Task.isCancelled, let self, self.generation == generation else { return }
                    self.endAttachment()
                    session.finishConnection(error: error)
                    return
                }
            }
        }
    }

    private func observeDaemonLink(_ events: ConnectionEventStore, generation: UUID) async {
        guard daemonLinkTask == nil else { return }
        var updates = await events.updates().makeAsyncIterator()
        guard let initial = await updates.next(isolation: MainActor.shared), !Task.isCancelled, self.generation == generation else { return }
        daemonLink = initial.link
        daemonLinkTask = Task { [weak self] in
            while let update = await updates.next(isolation: MainActor.shared) {
                guard !Task.isCancelled, let self, self.generation == generation else { return }
                guard self.daemonLink != update.link else { continue }
                self.daemonLink = update.link
                if case .up = update.link {
                    self.readyVersion &+= 1
                    self.openSignals?.yield(.linkReady(self.readyVersion))
                }
            }
        }
    }

    private func bind(
        _ handle: any PTYHandle,
        to session: SSHTerminalSession,
        opening: Opening,
        events: ConnectionEventStore,
        readyVersion: UInt64
    ) {
        inputs?.finish()
        inputTask?.cancel()
        self.handle = handle
        let generation = self.generation
        let attachmentID = handle.clientInstanceID
        let (stream, inputs) = AsyncStream.makeStream(of: Input.self)
        self.inputs = inputs
        session.terminal.inProcessCallbacks = .init(
            isRunning: { [weak self] in self?.handle?.clientInstanceID == attachmentID && self?.inputs != nil },
            sendData: { inputs.yield(.bytes(Data($0))) },
            resize: { inputs.yield(.size(TerminalSize(cols: $0, rows: $1))) },
            terminate: { [weak self] in self?.close() }
        )
        inputTask = Task { [weak self] in
            for await input in stream {
                guard !Task.isCancelled, self?.handle?.clientInstanceID == attachmentID else { return }
                do {
                    switch input {
                    case .bytes(let bytes):
                        try await handle.write(bytes)
                    case .size(let size):
                        try await handle.resize(size)
                    }
                } catch {
                    // Q41 delivers the terminal result through the read side.
                }
            }
        }
        noticeTask = Task { [weak session] in
            for await notice in handle.inputEvents {
                guard !Task.isCancelled else { return }
                session?.applyInputNotice(notice)
            }
        }
        stateTask = Task { [weak self, weak session] in
            for await snapshot in await events.session(handle.sessionID) {
                guard !Task.isCancelled, self?.generation == generation else { return }
                if let snapshot {
                    session?.applyConnectionSnapshot(snapshot)
                }
            }
        }
        outputTask = Task { [weak self, weak session] in
            for await chunk in handle.output {
                guard !Task.isCancelled, self?.handle?.clientInstanceID == attachmentID else { return }
                session?.terminal.receiveInProcessOutput(Array(chunk))
            }
            let result: Result<Int32?, any Error>
            do { result = .success(try await handle.waitExit()) }
            catch { result = .failure(error) }
            guard !Task.isCancelled, let self, let session, self.generation == generation else { return }
            self.stateTask?.cancel()
            self.stateTask = nil
            switch result {
            case .success(let exitCode):
                await self.noticeTask?.value
                guard !Task.isCancelled, self.generation == generation else { return }
                self.endAttachment()
                session.finishConnection(exitCode: exitCode)
            case .failure(let error as AirTTYConnError) where error.code == .daemonUnavailable:
                session.beginDaemonRestart()
                self.startOpening(
                    Opening(target: opening.target, size: opening.size, focusOnConnect: false),
                    for: session, replacing: handle, failedReadyVersion: readyVersion
                )
            case .failure(let error):
                await self.noticeTask?.value
                guard !Task.isCancelled, self.generation == generation else { return }
                self.endAttachment()
                session.finishConnection(error: error)
            }
        }
        session.terminal.acceptsShellInput = true
        session.terminal.syncPtyWindowSizeIfNeeded()
        if opening.focusOnConnect { session.terminal.requestFocusWhenAttached() }
    }

    private func endAttachment() {
        inputs?.finish()
        inputs = nil
        inputTask?.cancel()
        inputTask = nil
        daemonLinkTask?.cancel()
        daemonLinkTask = nil
        handle = nil
    }

    func reconnectNow(for session: SSHTerminalSession) {
        if session.status == .daemonRestarting {
            openSignals?.yield(.tryNow)
            return
        }
        guard let service, let sessionID = handle?.sessionID else { return }
        let generation = self.generation
        Task { [weak self, weak session] in
            do {
                try await service.reconnectNow(sessionID: sessionID)
            } catch {
                guard self?.generation == generation else { return }
                session?.reportReconnectFailure(error)
            }
        }
    }

    func shutdown() async {
        let opening = openTask
        close(detachManaged: true)
        await closeTask?.value
        await opening?.value
    }

    func close(detachManaged: Bool = false) {
        generation = UUID()
        openTask?.cancel()
        openTask = nil
        daemonLinkTask?.cancel()
        daemonLinkTask = nil
        openSignals = nil
        outputTask?.cancel()
        outputTask = nil
        stateTask?.cancel()
        stateTask = nil
        let noticeTask = self.noticeTask
        self.noticeTask = nil
        // Closing the descriptor wakes a suspended write. Cancelling it first would close
        // the wire before the handle can send the protocol close frame.
        inputs?.finish()
        inputs = nil
        if let handle {
            let inputTask = self.inputTask
            closeTask = Task {
                if detachManaged && handle.ptySessionID != nil {
                    _ = await handle.detach()
                    noticeTask?.cancel()
                } else {
                    await handle.close()
                    await noticeTask?.value
                }
                inputTask?.cancel()
            }
        } else {
            inputTask?.cancel()
            noticeTask?.cancel()
        }
        inputTask = nil
        handle = nil
    }

    func currentDirectory() async -> String? {
        guard let service, let sessionID = handle?.sessionID else { return nil }
        return try? await service.maintenance.cwd(sessionID: sessionID)
    }
}
