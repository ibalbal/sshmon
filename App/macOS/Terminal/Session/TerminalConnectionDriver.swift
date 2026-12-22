import Foundation
import os
import SSHMonCore

/// Renders a shared terminal attachment in one macOS terminal pane.
@MainActor
final class TerminalConnectionDriver {
    private enum Input: Sendable {
        case bytes(TerminalAdmittedInput)
        case deliver(TerminalAdmittedInput, sessionID: String, DeliveryContinuation)
        case size(TerminalSize)
    }

    private final class DeliveryContinuation: Sendable {
        private let pending: OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>

        init(_ continuation: CheckedContinuation<Bool, Never>) {
            pending = OSAllocatedUnfairLock(initialState: continuation)
        }

        func resume(returning value: Bool) {
            pending.withLock { slot in
                let continuation = slot
                slot = nil
                return continuation
            }?.resume(returning: value)
        }

        deinit {
            resume(returning: false)
        }
    }

    let service: (any ConnectionService)?
    private(set) var generation = UUID()
    private(set) var attached: AirTTYTerminalAttachedInfo?

    private var pendingAttached: AirTTYTerminalAttachedInfo?
    private var admission = TerminalSessionInputAdmission()
    private var attachment: AirTTYTerminalAttachment?
    private var eventTask: Task<Void, Never>?
    private var stateTask: Task<Void, Never>?
    private var inputTask: Task<Void, Never>?
    private var inputs: AsyncStream<Input>.Continuation?
    private var closeTask: Task<Void, Never>?

    init(service: (any ConnectionService)?) {
        self.service = service
    }

    deinit {
        eventTask?.cancel()
        stateTask?.cancel()
        inputs?.finish()
        let inputTask = self.inputTask
        if let attachment {
            Task {
                await attachment.close()
                inputTask?.cancel()
            }
        }
    }

    func open(
        _ target: AirTTYConnectionTarget,
        size: TerminalSize,
        for session: SSHTerminalSession,
        credentialSource: (any AirTTYCredentialSource)? = nil,
        requestContext: AirTTYConnectionRequestContext
    ) {
        close()
        guard let service else {
            session.finishConnection(error: AirTTYConnError(
                code: .routeUnavailable, message: AppLanguageStore.shared.tr("终端连接失败")
            ))
            return
        }

        let attachment = AirTTYTerminalAttachment(
            service: service,
            target: target,
            size: size,
            term: "xterm-256color",
            credentialSource: credentialSource,
            requestContext: requestContext
        )
        self.attachment = attachment
        bindInput(to: attachment, terminal: session.terminal)
        let closing = closeTask
        eventTask = Task { [weak self, weak session] in
            await closing?.value
            guard !Task.isCancelled else { return }
            await attachment.start(.new)
            for await event in attachment.events {
                guard !Task.isCancelled, let self, let session, self.attachment === attachment else { return }
                self.render(event, in: session, events: service.events, requestContext: requestContext)
            }
        }
    }

    private func bindInput(to attachment: AirTTYTerminalAttachment, terminal: SSHShellView) {
        let (stream, inputs) = AsyncStream<Input>.makeStream()
        self.inputs = inputs
        terminal.inProcessCallbacks = .init(
            isRunning: { [weak self, weak attachment] in
                guard let attachment else { return false }
                return self?.attachment === attachment
            },
            sendData: { [weak self] bytes, scope in
                guard let self else { return }
                let sessionID: String?
                switch scope {
                case .interactive: sessionID = nil
                case .currentAttachment:
                    guard let attached else { return }
                    sessionID = attached.sessionID
                }
                if let input = admission.admit(Data(bytes), forSessionID: sessionID) {
                    inputs.yield(.bytes(input))
                }
            },
            deliverData: { [weak self, weak attachment] bytes in
                guard let self, let attachment else { return false }
                return await self.deliverData(bytes, to: attachment)
            },
            resize: { inputs.yield(.size(TerminalSize(cols: $0, rows: $1))) },
            terminate: { [weak self] in self?.close() }
        )
        inputTask = Task { [weak self] in
            for await input in stream {
                switch input {
                case .bytes(let input): _ = try? await input.submit(to: attachment)
                case .deliver(let input, let sessionID, let reply):
                    guard let self, self.attachment === attachment, self.attached?.sessionID == sessionID else {
                        reply.resume(returning: false)
                        continue
                    }
                    do {
                        let sent = try await input.submit(to: attachment)
                        let stayedAttached = self.attachment === attachment && self.attached?.sessionID == sessionID
                        reply.resume(returning: sent && stayedAttached)
                    } catch {
                        reply.resume(returning: false)
                    }
                case .size(let size): await attachment.resize(size)
                }
            }
        }
    }

    private func deliverData(_ bytes: [UInt8], to attachment: AirTTYTerminalAttachment) async -> Bool {
        guard !bytes.isEmpty, self.attachment === attachment, let attached, let inputs,
              let input = admission.admit(Data(bytes), forSessionID: attached.sessionID) else {
            return false
        }
        let sessionID = attached.sessionID
        return await withCheckedContinuation { continuation in
            let reply = DeliveryContinuation(continuation)
            let result = inputs.yield(.deliver(input, sessionID: sessionID, reply))
            if case .terminated = result {
                reply.resume(returning: false)
            }
        }
    }

    private func render(
        _ event: AirTTYTerminalEvent, in session: SSHTerminalSession, events: ConnectionEventStore,
        requestContext: AirTTYConnectionRequestContext
    ) {
        admission.observe(event)
        switch event {
        case .attached(let info):
            pendingAttached = info
        case .controlChanged:
            guard let info = pendingAttached else { break }
            pendingAttached = nil
            generation = UUID()
            attached = info
            session.applyAttachedConnection(info)
            observeState(for: info.sessionID, in: session, events: events)
        case .output(let segment):
            session.receiveAttachedOutput(segment.bytes, generation: generation)
        case .input(let notice):
            session.applyInputNotice(notice)
        case .shellReplaced, .streamGap, .replayEnded, .routeChanged, .controlDenied, .reconnecting, .reconnected:
            break // P2-05/06 接入
        case .daemonRestarting:
            pendingAttached = nil
            stateTask?.cancel()
            stateTask = nil
            session.beginDaemonRestart()
        case .reconnectFailed(let error):
            session.reportReconnectFailure(error)
        case .ended(let exitCode, let error):
            if let error, attached == nil, requestContext.source == .foreground {
                AirTTYConnectionPresentation.shared.reportOpenFailure(
                    error, host: session.server.displayName, username: session.server.username, owner: session.id
                )
            } else if let error, error.code == .policyDenied {
                session.streamDenial = error
            }
            generation = UUID()
            forgetAttachment()
            session.finishConnection(exitCode: exitCode, error: error)
        }
    }

    private func observeState(
        for sessionID: String, in session: SSHTerminalSession, events: ConnectionEventStore
    ) {
        stateTask?.cancel()
        stateTask = Task { [weak session] in
            for await snapshot in await events.session(sessionID) {
                guard !Task.isCancelled else { return }
                if let snapshot { session?.applyConnectionSnapshot(snapshot) }
            }
        }
    }

    func reconnectNow() {
        guard let attachment else { return }
        Task { await attachment.reconnectNow() }
    }

    func shutdown() async {
        stopAttachment(detaching: true)
        await closeTask?.value
    }

    func close() {
        stopAttachment(detaching: false)
    }

    private func stopAttachment(detaching: Bool) {
        generation = UUID()
        let attachment = self.attachment
        let inputTask = self.inputTask
        eventTask?.cancel()
        forgetAttachment()
        guard let attachment else { return }
        let closing = closeTask
        closeTask = Task {
            await closing?.value
            if detaching {
                await attachment.detach()
            } else {
                await attachment.close()
            }
            inputTask?.cancel()
        }
    }

    private func forgetAttachment() {
        stateTask?.cancel()
        stateTask = nil
        inputs?.finish()
        inputs = nil
        inputTask = nil
        eventTask = nil
        attachment = nil
        attached = nil
        pendingAttached = nil
        admission = TerminalSessionInputAdmission()
    }

    func currentDirectory() async -> String? {
        guard let service, let sessionID = attached?.sessionID else { return nil }
        return try? await service.maintenance.cwd(sessionID: sessionID)
    }
}
