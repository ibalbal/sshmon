import Foundation
import SSHMonCore

/// Binds one terminal pane to a PTY attachment. The service owns routing and reconnect policy.
@MainActor
final class TerminalConnectionDriver {
    private enum Input: Sendable {
        case bytes(Data)
        case size(TerminalSize)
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
    private var resume: AirTTYPTYResume?

    init(service: (any ConnectionService)?) {
        self.service = service
    }

    deinit {
        openTask?.cancel()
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
        focusOnConnect: Bool
    ) {
        guard let service else {
            session.finishConnection(error: AirTTYConnError(
                code: .routeUnavailable, message: AppLanguageStore.shared.tr("终端连接失败")
            ))
            return
        }

        let generation = UUID()
        self.generation = generation
        let previousHandle = handle
        let previousOutput = outputTask
        let previousNotices = noticeTask
        let previousInput = inputTask
        let previousClose = closeTask
        stateTask?.cancel()
        inputs?.finish()

        openTask = Task { [weak self, weak session] in
            defer {
                if self?.generation == generation { self?.openTask = nil }
            }
            await previousClose?.value
            var resume = self?.resume
            if let previousHandle, let id = previousHandle.ptySessionID, resume == nil {
                // Detach has its own bounded socket shutdown and wakes a blocked write.
                let offset = await previousHandle.detach()
                previousInput?.cancel()
                await previousOutput?.value
                resume = AirTTYPTYResume(ptySessionID: id, resumeOffset: offset)
            }
            guard !Task.isCancelled, self?.generation == generation else { return }
            self?.resume = resume

            do {
                let next = try await service.openPTY(target, size: size, term: "xterm-256color", resume: resume)
                guard !Task.isCancelled, let self, let session, self.generation == generation else {
                    await next.close()
                    return
                }
                // A replacement settles input queued on the previous attachment. Its notice
                // must reach the pane before the new attachment starts reporting notices.
                await previousNotices?.value
                guard !Task.isCancelled, self.generation == generation else {
                    await next.close()
                    return
                }
                self.resume = nil
                self.bind(next, to: session, events: service.events, focusOnConnect: focusOnConnect)
            } catch {
                guard !Task.isCancelled, let self, let session, self.generation == generation else { return }
                if (error as? AirTTYConnError)?.code == .sessionNotFound {
                    await previousNotices?.value
                    guard !Task.isCancelled, self.generation == generation else { return }
                    self.resume = nil
                    self.handle = nil
                }
                session.finishConnection(error: error)
            }
        }
    }

    private func bind(
        _ handle: any PTYHandle,
        to session: SSHTerminalSession,
        events: ConnectionEventStore,
        focusOnConnect: Bool
    ) {
        self.handle = handle
        let generation = self.generation
        let (stream, inputs) = AsyncStream.makeStream(of: Input.self)
        self.inputs = inputs
        session.terminal.inProcessCallbacks = .init(
            isRunning: { [weak self] in self?.generation == generation && self?.inputs != nil },
            sendData: { inputs.yield(.bytes(Data($0))) },
            resize: { inputs.yield(.size(TerminalSize(cols: $0, rows: $1))) },
            terminate: { [weak self] in self?.close() }
        )
        inputTask = Task { [weak self, weak session] in
            for await input in stream {
                guard !Task.isCancelled, self?.handle?.sessionID == handle.sessionID else { return }
                do {
                    switch input {
                    case .bytes(let bytes):
                        try await handle.write(bytes)
                        let queued = await handle.queuedInputBytes
                        if self?.handle?.sessionID == handle.sessionID { session?.queuedInputBytes = queued }
                    case .size(let size):
                        try await handle.resize(size)
                    }
                } catch {
                    // The read side delivers the authoritative terminal result.
                }
            }
        }
        noticeTask = Task { [weak session] in
            for await notice in handle.inputEvents {
                guard !Task.isCancelled else { return }
                session?.lastInputNotice = notice
                if case .discarded = notice { session?.lastDiscardedInput = notice }
                session?.queuedInputBytes = await handle.queuedInputBytes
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
                guard !Task.isCancelled, self?.handle?.sessionID == handle.sessionID else { return }
                session?.terminal.receiveInProcessOutput(Array(chunk))
            }
            let result: Result<Int32?, any Error>
            do { result = .success(try await handle.waitExit()) }
            catch { result = .failure(error) }
            let interrupted = await handle.wasTransportInterrupted
            guard !Task.isCancelled, let self, self.generation == generation else { return }
            self.inputs?.finish()
            self.inputs = nil
            self.stateTask?.cancel()
            self.stateTask = nil
            if interrupted, let id = handle.ptySessionID {
                let offset = await handle.detach()
                guard self.generation == generation else { return }
                self.resume = AirTTYPTYResume(ptySessionID: id, resumeOffset: offset)
            } else {
                self.handle = nil
            }
            guard self.generation == generation else { return }
            switch result {
            case .success(let exitCode): session?.finishConnection(exitCode: exitCode)
            case .failure(let error): session?.finishConnection(error: error)
            }
        }
        session.queuedInputBytes = 0
        session.terminal.acceptsShellInput = true
        session.terminal.syncPtyWindowSizeIfNeeded()
        if focusOnConnect { session.terminal.requestFocusWhenAttached() }
    }

    func reconnectNow() {
        guard let service, let sessionID = handle?.sessionID else { return }
        Task {
            try? await service.reconnectNow(sessionID: sessionID)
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
        outputTask?.cancel()
        outputTask = nil
        stateTask?.cancel()
        stateTask = nil
        noticeTask?.cancel()
        noticeTask = nil
        // Closing the descriptor wakes a suspended write. Cancelling it first would close
        // the wire before the handle can send the protocol close frame.
        inputs?.finish()
        inputs = nil
        if let handle {
            let inputTask = self.inputTask
            closeTask = Task {
                if detachManaged && handle.ptySessionID != nil {
                    _ = await handle.detach()
                } else {
                    await handle.close()
                }
                inputTask?.cancel()
            }
        } else {
            inputTask?.cancel()
        }
        inputTask = nil
        handle = nil
        resume = nil
    }

    func currentDirectory() async -> String? {
        guard let service, let sessionID = handle?.sessionID else { return nil }
        return try? await service.maintenance.cwd(sessionID: sessionID)
    }
}
