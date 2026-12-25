import Foundation
import os

/// The registry never performs filesystem work while locked. Resolve the existing prefix even
/// when the Store has not created the leaf yet.
private final class AuthorityReference: @unchecked Sendable {
    weak var value: TerminalCheckpointAuthority?
    init(_ value: TerminalCheckpointAuthority) { self.value = value }
}

final class TerminalCheckpointAuthority: @unchecked Sendable {
    private static let registry = OSAllocatedUnfairLock(initialState: [String: AuthorityReference]())

    static func shared(for directory: URL) -> TerminalCheckpointAuthority {
        var prefix = directory.standardizedFileURL
        var suffix = [String]()
        while !FileManager.default.fileExists(atPath: prefix.path), prefix.path != "/" {
            suffix.append(prefix.lastPathComponent)
            prefix.deleteLastPathComponent()
        }
        let path = suffix.reversed().reduce(prefix.resolvingSymlinksInPath()) {
            $0.appendingPathComponent($1, isDirectory: true)
        }.path
        return registry.withLock { registry in
            if let existing = registry[path]?.value { return existing }
            registry = registry.filter { $0.value.value != nil }
            let value = TerminalCheckpointAuthority()
            registry[path] = AuthorityReference(value)
            return value
        }
    }

    struct Slot {
        var version: UInt64 = 0
        var file: CheckpointFile?
        var lastSave: UInt64 = 0
        var displayed: Set<UInt64> = []
    }

    enum WriteState {
        case readOnly
        case live
        case finalizing
    }

    struct Session {
        let binding: CheckpointBinding
        let context: TerminalCheckpointContext
        var writeState: WriteState
        var slot: UInt64
        var migrating: CheckpointFile?
        var started = false
    }

    // All state below, including grant consumption, is serialized by this single lock.
    let lock = NSLock()
    let issuer = UUID()
    private var sequence: UInt64
    private(set) var exhausted = false
    var attachmentStops: [UInt64: @Sendable () -> Void] = [:]
    var connections: [UInt64: (binding: CheckpointConnection, order: UInt64?, started: Bool)] = [:]
    var accounts: [String: CheckpointLogin] = [:]
    var quarantine: [String: CheckpointCleanup] = [:]
    var sessions: [UInt64: Session] = [:]
    var fences: [CheckpointIdentity: UInt64] = [:]
    var slots: [UUID: Slot] = [:]
    var pending: [CheckpointIdentity: AirTTYCheckpointRemovalPermit] = [:]

    static func standalone() -> TerminalCheckpointAuthority { .init() }

    private init(sequence: UInt64 = 0) { self.sequence = sequence }

    #if DEBUG
    static func nearExhaustion(remaining: UInt64) -> TerminalCheckpointAuthority {
        TerminalCheckpointAuthority(sequence: .max - remaining)
    }
    #endif

    func nextLocked() -> UInt64? {
        guard sequence < .max else { exhausted = true; return nil }
        sequence += 1
        return sequence
    }

    func liveLocked(_ login: CheckpointLogin) -> Bool {
        !exhausted && login.issuer == issuer && accounts[login.account] == login
    }

    /// Trusted sign-in assembly only. Asynchronous work must retain its original login.
    func signIn(account: String) -> CheckpointLogin? {
        lock.withLock {
            guard !account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  quarantine[account] == nil else { return nil }
            if let current = accounts[account], liveLocked(current) { return current }
            guard let epoch = nextLocked() else { return nil }
            let login = CheckpointLogin(issuer: issuer, account: account, epoch: epoch)
            accounts[account] = login
            return login
        }
    }

    func access(_ context: TerminalCheckpointContext) -> AirTTYCheckpointAccess? {
        lock.withLock {
            guard liveLocked(context.login),
                  context.canRestoreExistingCheckpoint else { return nil }
            return AirTTYCheckpointAccess(context: context)
        }
    }

    func isCurrent(_ login: CheckpointLogin) -> Bool {
        lock.withLock { liveLocked(login) }
    }

    func isCurrent(_ access: AirTTYCheckpointAccess) -> Bool {
        lock.withLock { liveLocked(access.login) }
    }

    /// Register only the transaction coordinator's verified initial catalog, before admission.
    func registerCommitted(_ file: CheckpointFile) -> Bool {
        lock.withLock {
            let id = file.identity.session
            guard slots[id] == nil, let version = nextLocked() else { return false }
            slots[id] = Slot(version: version, file: file)
            return true
        }
    }

    func bind(_ access: AirTTYCheckpointAccess, session: UUID, hosting: TerminalHosting,
              pty: String?, target: CheckpointTarget, scope: AirTTYAttachAccessScope?) -> CheckpointBinding? {
        guard let key = CheckpointIdentity(context: access.context, session: session, hosting: hosting,
                                           pty: pty, target: target), scope != .guest else { return nil }
        return lock.withLock {
            guard liveLocked(access.login), let serial = nextLocked() else { return nil }
            let binding = CheckpointBinding(login: access.login, identity: key, serial: serial)
            let slot = slots[session] ?? Slot()
            return installLocked(Session(binding: binding, context: access.context,
                                         writeState: scope == .owner ? .live : .readOnly,
                                         slot: slot.version), in: slot)
        }
    }

    /// Installation and display protection have the same linearization point.
    private func installLocked(_ state: Session, in current: Slot) -> CheckpointBinding {
        let binding = state.binding
        var slot = current
        if slot.file == nil || slot.file?.identity == binding.identity {
            slot.displayed.insert(binding.serial)
        }
        slots[binding.identity.session] = slot
        sessions[binding.serial] = state
        return binding
    }

    func sessionLocked(_ binding: CheckpointBinding) -> Session? {
        guard liveLocked(binding.login), let state = sessions[binding.serial],
              state.binding == binding else { return nil }
        return state
    }

    func isCurrent(_ binding: CheckpointBinding) -> Bool {
        lock.withLock { sessionLocked(binding) != nil }
    }

    func endLocked(_ binding: CheckpointBinding, at order: UInt64) {
        let removed = sessions.removeValue(forKey: binding.serial)
        slots[binding.identity.session]?.displayed.remove(binding.serial)
        if removed?.writeState != .readOnly, pending[binding.identity] == nil {
            fences[binding.identity] = order
        }
    }

    func end(_ binding: CheckpointBinding) {
        lock.withLock {
            guard sessionLocked(binding) != nil, let order = nextLocked() else { return }
            endLocked(binding, at: order)
        }
    }

    /// Called only with the verified attachment event. Never infer a replacement from route changes.
    func attached(_ binding: CheckpointBinding, hosting: TerminalHosting, pty: String?,
                  scope: AirTTYAttachAccessScope?, replacedSession: Bool) -> CheckpointBinding? {
        lock.withLock {
            guard let old = sessionLocked(binding), let serial = nextLocked() else { return nil }
            let from = binding.identity
            guard let slot = slots[from.session] else { return nil }
            endLocked(binding, at: serial)
            guard scope == .owner, pending[from] == nil,
                  let to = CheckpointIdentity(context: old.context, session: from.session, hosting: hosting,
                                              pty: pty, target: .unspecified) else { return nil }
            var migrating = old.migrating
            if from != to {
                guard replacedSession, case .managed = from.host, case .managed = to.host,
                      slot.version == old.slot, pending[to] == nil,
                      slot.file == nil || slot.file?.identity == from || slot.file == migrating else { return nil }
                migrating = slot.file
                for oldSession in sessions.values where oldSession.binding.identity == from {
                    endLocked(oldSession.binding, at: serial)
                }
                fences[to] = serial
            }
            let new = CheckpointBinding(login: binding.login, identity: to, serial: serial)
            guard let current = slots[from.session] else { return nil }
            return installLocked(Session(binding: new, context: old.context, writeState: .live, slot: old.slot,
                                         migrating: migrating, started: old.started), in: current)
        }
    }

    func grantLocked(_ binding: CheckpointBinding, _ op: CheckpointOperation) -> CheckpointGrant? {
        let key = binding.identity
        guard sessionLocked(binding) != nil, pending[key] == nil, let order = nextLocked() else { return nil }
        let slot = slots[key.session] ?? Slot()
        return CheckpointGrant(binding, fence: fences[key] ?? 0, slot: slot.version,
                               expected: slot.file, operation: op, order: order)
    }

    func validLocked(_ grant: CheckpointGrant) -> Bool {
        let key = grant.binding.identity
        let slot = slots[key.session] ?? Slot()
        guard sessionLocked(grant.binding) != nil, !grant.consumed, pending[key] == nil,
              grant.fence == fences[key, default: 0], grant.slot == slot.version else { return false }
        return grant.expected == slot.file && grant.order > slot.lastSave
    }

    struct DirtyPeriod: Equatable {
        let binding: CheckpointBinding
        let fence: UInt64
    }

    // Scheduling records a lifecycle only. No save operation exists until capture is due.
    func dirtyPeriod(_ binding: CheckpointBinding) -> DirtyPeriod? {
        lock.withLock {
            guard sessionLocked(binding) != nil, pending[binding.identity] == nil else { return nil }
            return DirtyPeriod(binding: binding, fence: fences[binding.identity] ?? 0)
        }
    }

    func issuePeriodicSave(_ period: DirtyPeriod) -> AirTTYCheckpointSavePermit? {
        lock.withLock {
            guard period.fence == (fences[period.binding.identity] ?? 0) else { return nil }
            return issueSaveLocked(period.binding)
        }
    }

    func issueSave(_ binding: CheckpointBinding) -> AirTTYCheckpointSavePermit? {
        lock.withLock { issueSaveLocked(binding) }
    }

    /// Atomically retires all earlier in-flight saves for this identity, closes this binding to
    /// future saves, and issues one terminal save permit at the new fence when persistence is allowed.
    /// Even when no permit can be issued (e.g. a sibling binding holds a pending removal), this
    /// binding exits `.live` so it can never resurrect writes later, while remaining live for reads/forget.
    func issueFinalSave(_ binding: CheckpointBinding) -> AirTTYCheckpointSavePermit? {
        lock.withLock {
            guard let state = sessionLocked(binding), state.writeState == .live else { return nil }
            let key = binding.identity
            sessions[binding.serial]?.writeState = .readOnly
            guard state.context.allowsPersistence, pending[key] == nil else { return nil }
            let slot = slots[key.session] ?? Slot()
            if let file = slot.file, file.identity != key {
                guard file == state.migrating, slot.version == state.slot, pending[file.identity] == nil else { return nil }
            }
            guard let fence = nextLocked(), let order = nextLocked() else { return nil }
            fences[key] = fence
            sessions[binding.serial]?.writeState = .finalizing
            let grant = CheckpointGrant(binding, fence: fence, slot: slot.version,
                                        expected: slot.file, operation: .save, order: order)
            return AirTTYCheckpointSavePermit(grant: grant)
        }
    }

    /// Closes a settled terminal save without advancing the fence (already advanced by `issueFinalSave`).
    func finishFinalSave(_ permit: AirTTYCheckpointSavePermit) {
        lock.withLock {
            permit.grant.consumed = true
            let serial = permit.grant.binding.serial
            if sessions[serial]?.writeState == .finalizing {
                sessions[serial]?.writeState = .readOnly
            }
        }
    }

    private func issueSaveLocked(_ binding: CheckpointBinding) -> AirTTYCheckpointSavePermit? {
        guard let state = sessionLocked(binding), state.writeState == .live,
              state.context.allowsPersistence else { return nil }
        let key = binding.identity
        let slot = slots[key.session] ?? Slot()
        if let file = slot.file, file.identity != key {
            guard file == state.migrating, slot.version == state.slot, pending[file.identity] == nil else { return nil }
        }
        guard let grant = grantLocked(binding, .save) else { return nil }
        return AirTTYCheckpointSavePermit(grant: grant)
    }

    func isCurrent(_ permit: AirTTYCheckpointSavePermit) -> Bool {
        lock.withLock { validLocked(permit.grant) && permit.grant.operation == .save }
    }

    /// Admission and joining are a single synchronous scheduler state change.
    func join(_ permit: AirTTYCheckpointSavePermit, binding: CheckpointBinding,
              snapshot: UInt64, requested: UInt64, registerWaiter: () -> Void) -> Bool {
        lock.withLock {
            guard snapshot == requested, permit.grant.binding == binding,
                  permit.grant.operation == .save, validLocked(permit.grant) else { return false }
            registerWaiter()
            return true
        }
    }

    func issueRead(_ binding: CheckpointBinding, file: CheckpointFile, display: Bool = false) -> CheckpointGrant? {
        lock.withLock {
            guard binding.identity == file.identity,
                  slots[file.identity.session]?.file == file else { return nil }
            return grantLocked(binding, display ? .display : .publish)
        }
    }

    @MainActor
    func publish(_ grant: CheckpointGrant, install: @MainActor () -> Void) -> Bool {
        lock.withLock {
            guard grant.operation == .publish, validLocked(grant) else { return false }
            grant.consumed = true
            install()
            return true
        }
    }

    func protectDisplay(_ grant: CheckpointGrant) -> Bool {
        lock.withLock {
            guard grant.operation == .display, validLocked(grant),
                  var slot = slots[grant.binding.identity.session] else { return false }
            grant.consumed = true
            slot.displayed.insert(grant.binding.serial)
            slots[grant.binding.identity.session] = slot
            return true
        }
    }

    func releaseDisplay(_ binding: CheckpointBinding) {
        lock.withLock {
            guard sessionLocked(binding) != nil else { return }
            slots[binding.identity.session]?.displayed.remove(binding.serial)
        }
    }

    /// Atomically derives a one-shot `.start` permit from a still-valid `.publish` grant
    /// under `authority.lock`, inheriting the original binding, fence, slot, and expected file.
    func deriveStartFromPublishLocked(
        _ publishGrant: CheckpointGrant,
        intent: AirTTYTerminalOpenIntent
    ) -> AirTTYTerminalStartPermit? {
        guard publishGrant.operation == .publish, validLocked(publishGrant),
              publishGrant.binding.identity.matches(intent),
              sessions[publishGrant.binding.serial]?.started == false,
              let order = nextLocked() else { return nil }
        let startGrant = CheckpointGrant(
            publishGrant.binding,
            fence: publishGrant.fence,
            slot: publishGrant.slot,
            expected: publishGrant.expected,
            operation: .start(intent),
            order: order
        )
        return AirTTYTerminalStartPermit(authority: self, source: .archive(startGrant))
    }

    func startLocked(_ binding: CheckpointBinding, intent: AirTTYTerminalOpenIntent) -> AirTTYTerminalStartPermit? {
        guard binding.identity.matches(intent), sessionLocked(binding)?.started == false,
              let grant = grantLocked(binding, .start(intent)) else { return nil }
        return AirTTYTerminalStartPermit(authority: self, source: .archive(grant))
    }

    func issueStart(_ binding: CheckpointBinding, intent: AirTTYTerminalOpenIntent) -> AirTTYTerminalStartPermit? {
        lock.withLock { startLocked(binding, intent: intent) }
    }

    /// For explicit connections before attachment, without a verified archive identity.
    func connection(login: CheckpointLogin?, intent: AirTTYTerminalOpenIntent) -> CheckpointConnection? {
        if case .restore(let resume) = intent, CheckpointTarget(resume.ptySessionID) == .invalid { return nil }
        return lock.withLock {
            guard login.map(liveLocked) ?? true, let serial = nextLocked() else { return nil }
            let connection = CheckpointConnection(issuer: issuer, login: login, serial: serial, intent: intent)
            connections[serial] = (connection, nil, false)
            return connection
        }
    }

    func issueStart(_ connection: CheckpointConnection) -> AirTTYTerminalStartPermit? {
        lock.withLock {
            guard let state = connections[connection.serial], state.binding == connection,
                  state.order == nil, let order = nextLocked() else { return nil }
            connections[connection.serial]?.order = order
            return AirTTYTerminalStartPermit(authority: self, source: .connection(connection, order: order))
        }
    }

    func isCurrent(_ connection: CheckpointConnection) -> Bool {
        lock.withLock { !exhausted && connections[connection.serial]?.binding == connection }
    }

    func end(_ connection: CheckpointConnection) {
        lock.withLock {
            guard connections[connection.serial]?.binding == connection else { return }
            connections[connection.serial] = nil
        }
    }

    /// The attachment supplies only its isolated idle → opening transition and task registration.
    func commitStart(_ permit: AirTTYTerminalStartPermit, intent: AirTTYTerminalOpenIntent,
                     enterOpening: () -> Void) -> AirTTYTerminalStartResult {
        lock.withLock {
            guard permit.authority === self, !exhausted else { return .revoked }
            if let lifetime = permit.lifetime, connections[lifetime.serial]?.binding != lifetime { return .revoked }
            switch permit.source {
            case .archive(let grant):
                guard grant.operation == .start(intent), validLocked(grant) else { return .revoked }
                grant.consumed = true
                guard sessions[grant.binding.serial]?.started == false else { return .alreadyStarted }
                sessions[grant.binding.serial]?.started = true
            case .connection(let connection, let order):
                guard connection.intent == intent, let state = connections[connection.serial],
                      state.binding == connection, state.order == order else { return .revoked }
                guard !state.started else { return .alreadyStarted }
                connections[connection.serial]?.started = true
            }
            enterOpening()
            return .started
        }
    }
}
