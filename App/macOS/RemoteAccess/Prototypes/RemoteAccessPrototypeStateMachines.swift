import Foundation
import Observation

// MARK: - Surface 1: Host Queue <-> iPhone Client Single-Request Event Bus

enum RemoteAccessConfirmationDecision: Equatable, Sendable {
    case allowOnce
    case alwaysAllow
    case deny
}

enum RemoteAccessConfirmationResolution: Equatable, Sendable {
    case allowedOnce(requestID: String)
    case alwaysAllowed(requestID: String)
    case denied(requestID: String)
    case expired(requestID: String)
    case canceledByClient(requestID: String)

    var requestID: String {
        switch self {
        case .allowedOnce(let id), .alwaysAllowed(let id), .denied(let id), .expired(let id), .canceledByClient(let id):
            id
        }
    }
}

/// Bridges simulated single-`requestID` terminal events between the macOS host queue
/// and the isolated iPhone client pending sheet without sharing queue ownership.
final class RemoteAccessConfirmationBus {
    weak var hostQueue: RemoteAccessConfirmationQueueState?
    weak var client: RemoteAccessClientPendingRequestState?

    func publishHostResolution(_ resolution: RemoteAccessConfirmationResolution) {
        client?.receiveHostResolution(resolution)
    }

    @discardableResult
    func publishClientCancel(requestID: String) -> Bool {
        hostQueue?.handleClientCancel(for: requestID) ?? false
    }
}

// MARK: - Surface 1A: macOS Host Single-Modal Confirmation Queue

@Observable
final class RemoteAccessConfirmationQueueState {
    let clock: RemoteAccessPrototypeClockSource
    weak var eventBus: RemoteAccessConfirmationBus?
    var activeRequest: RemoteAccessConfirmationRequest?
    var queuedRequests: [RemoteAccessConfirmationRequest]
    var lastResolution: RemoteAccessConfirmationResolution?

    init(
        activeRequest: RemoteAccessConfirmationRequest?,
        queuedRequests: [RemoteAccessConfirmationRequest] = [],
        clock: RemoteAccessPrototypeClockSource = .fixed(),
        eventBus: RemoteAccessConfirmationBus? = nil
    ) {
        self.activeRequest = activeRequest; self.queuedRequests = queuedRequests
        self.clock = clock; self.eventBus = eventBus
    }

    var now: Date { clock.now }
    var queuedCount: Int { queuedRequests.count }
    var showsQueueFooter: Bool { !queuedRequests.isEmpty }

    /// Re-samples real elapsed time from `clock.sampleNow()`, expiring overdue requests fail-closed.
    func syncClock() {
        let currentNow = clock.sampleNow()
        var expiredIDs: [String] = []
        queuedRequests.removeAll { req in
            guard req.isExpired(at: currentNow) else { return false }
            expiredIDs.append(req.requestID)
            return true
        }
        for id in expiredIDs { eventBus?.publishHostResolution(.expired(requestID: id)) }
        while let current = activeRequest, current.isExpired(at: currentNow) {
            let resolution = RemoteAccessConfirmationResolution.expired(requestID: current.requestID)
            lastResolution = resolution
            eventBus?.publishHostResolution(resolution)
            promoteNextValidRequest(at: currentNow)
        }
    }

    @discardableResult
    func submitDecision(_ decision: RemoteAccessConfirmationDecision, for requestID: String) -> Bool {
        syncClock()
        guard let current = activeRequest, current.requestID == requestID else { return false }
        if decision == .alwaysAllow && !current.allowsAlwaysAllow { return false }
        let resolution: RemoteAccessConfirmationResolution = switch decision {
        case .allowOnce: .allowedOnce(requestID: current.requestID)
        case .alwaysAllow: .alwaysAllowed(requestID: current.requestID)
        case .deny: .denied(requestID: current.requestID)
        }
        lastResolution = resolution
        eventBus?.publishHostResolution(resolution)
        promoteNextValidRequest(at: clock.sampleNow())
        return true
    }

    /// Removes a single canceled `requestID` from host queue without disturbing unrelated requests.
    /// Host is the single terminal authority: runs `syncClock()` once and publishes the resulting
    /// terminal resolution (`.expired` or `.canceledByClient`) back to the client.
    @discardableResult
    func handleClientCancel(for requestID: String) -> Bool {
        syncClock()
        if activeRequest?.requestID == requestID {
            let resolution = RemoteAccessConfirmationResolution.canceledByClient(requestID: requestID)
            lastResolution = resolution
            eventBus?.publishHostResolution(resolution)
            promoteNextValidRequest(at: clock.sampleNow())
            return true
        }
        if let index = queuedRequests.firstIndex(where: { $0.requestID == requestID }) {
            queuedRequests.remove(at: index)
            eventBus?.publishHostResolution(.canceledByClient(requestID: requestID))
            return true
        }
        return false
    }

    private func promoteNextValidRequest(at currentNow: Date) {
        queuedRequests.removeAll { $0.isExpired(at: currentNow) }
        activeRequest = queuedRequests.isEmpty ? nil : queuedRequests.removeFirst()
    }

    static func previewOwnDevice(clock: RemoteAccessPrototypeClockSource = .fixed()) -> Self {
        let anchor = clock.now
        return Self(
            activeRequest: .ownDevice(createdAtAnchor: anchor),
            queuedRequests: [.queuedSecondary(createdAtAnchor: anchor), .guestSingleSession(createdAtAnchor: anchor)],
            clock: clock
        )
    }

    static func previewGuestShare(clock: RemoteAccessPrototypeClockSource = .fixed()) -> Self {
        let anchor = clock.now
        return Self(
            activeRequest: .guestSingleSession(createdAtAnchor: anchor),
            queuedRequests: [.queuedSecondary(createdAtAnchor: anchor)],
            clock: clock
        )
    }
}

// MARK: - Surface 1B: iPhone Client Single-Request Pending Wait (§2.7, strictly separate from host queue)

@Observable
final class RemoteAccessClientPendingRequestState {
    enum Outcome: Equatable, Sendable {
        case waiting, allowed, denied, expired, canceled
    }

    let request: RemoteAccessConfirmationRequest
    let clock: RemoteAccessPrototypeClockSource
    weak var eventBus: RemoteAccessConfirmationBus?
    var outcome: Outcome = .waiting

    init(
        request: RemoteAccessConfirmationRequest,
        clock: RemoteAccessPrototypeClockSource = .fixed(),
        eventBus: RemoteAccessConfirmationBus? = nil
    ) {
        self.request = request
        self.clock = clock
        self.eventBus = eventBus
    }

    var remainingSeconds: Int { request.remainingSeconds(at: clock.now) }
    var countdownFraction: Double { request.countdownFraction(at: clock.now) }

    func syncClock() {
        let currentNow = clock.sampleNow()
        if outcome == .waiting, request.isExpired(at: currentNow) {
            outcome = .expired
        }
    }

    @discardableResult
    func cancel() -> Bool {
        guard outcome == .waiting else { return false }
        if let eventBus {
            // Host is the single terminal authority; outcome updates strictly from host receipt.
            _ = eventBus.publishClientCancel(requestID: request.requestID)
            return outcome == .canceled
        }
        syncClock()
        guard outcome == .waiting else { return false }
        outcome = .canceled
        return true
    }

    func receiveHostResolution(_ resolution: RemoteAccessConfirmationResolution) {
        guard outcome == .waiting, resolution.requestID == request.requestID else { return }
        switch resolution {
        case .allowedOnce, .alwaysAllowed: outcome = .allowed
        case .denied: outcome = .denied
        case .expired: outcome = .expired
        case .canceledByClient: outcome = .canceled
        }
    }

    var resolution: RemoteAccessConfirmationResolution? {
        switch outcome {
        case .waiting: nil
        case .allowed: .allowedOnce(requestID: request.requestID)
        case .denied: .denied(requestID: request.requestID)
        case .expired: .expired(requestID: request.requestID)
        case .canceled: .canceledByClient(requestID: request.requestID)
        }
    }
}

// MARK: - Surface 2: Interaction-Unavailable Rejection State Machine

@Observable
final class RemoteAccessInteractionUnavailableState {
    enum ConnectionPath: Equatable, Sendable {
        case afterManualRetry(deviceName: String)
        case directFromDevicesList(deviceName: String, availability: RemoteAccessDeviceRosterEntry.Availability)
    }

    enum Phase: Equatable, Sendable {
        case rejected(attempt: Int)
        case retrying(attempt: Int, requestToken: UUID)
        case connected(ConnectionPath)
        case devicesList
    }

    let devices: [RemoteAccessDeviceRosterEntry]
    var selectedDevice: RemoteAccessDeviceRosterEntry
    let responder: RemoteAccessPrototypeResponder
    var phase: Phase = .rejected(attempt: 1)
    private var activeRetryTask: Task<Void, Never>?
    private var activeRetryToken: UUID?

    init(
        devices: [RemoteAccessDeviceRosterEntry] = RemoteAccessDeviceRosterEntry.previewDevices,
        selectedDevice: RemoteAccessDeviceRosterEntry? = nil,
        responder: RemoteAccessPrototypeResponder = .interactiveDefault()
    ) {
        let list = devices.isEmpty ? RemoteAccessDeviceRosterEntry.previewDevices : devices
        self.devices = list
        self.selectedDevice = selectedDevice ?? list[0]
        self.responder = responder
    }

    var targetDeviceName: String { selectedDevice.name }

    @MainActor
    @discardableResult
    func tapManualRetry() -> Task<Void, Never>? {
        let nextAttempt: Int
        switch phase {
        case .rejected(let n): nextAttempt = n + 1
        case .retrying: return nil
        case .connected, .devicesList: nextAttempt = 1
        }
        cancelActiveRetry()
        let token = UUID()
        let device = selectedDevice
        activeRetryToken = token
        phase = .retrying(attempt: nextAttempt, requestToken: token)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome: RemoteAccessRetryOutcome
            do {
                outcome = try await self.responder.performRetry(device.id, nextAttempt)
            } catch {
                guard !Task.isCancelled, self.activeRetryToken == token else { return }
                self.activeRetryTask = nil; self.activeRetryToken = nil
                self.phase = .rejected(attempt: nextAttempt)
                return
            }
            guard !Task.isCancelled, self.activeRetryToken == token else { return }
            self.activeRetryTask = nil; self.activeRetryToken = nil
            switch outcome {
            case .stillUnavailable: self.phase = .rejected(attempt: nextAttempt)
            case .hostUnlockedConnected: self.phase = .connected(.afterManualRetry(deviceName: device.name))
            }
        }
        activeRetryTask = task
        return task
    }

    @MainActor
    func navigateBackToDevices() {
        cancelActiveRetry()
        phase = .devicesList
    }

    @MainActor
    func selectDevice(_ entry: RemoteAccessDeviceRosterEntry) {
        cancelActiveRetry()
        selectedDevice = entry
        switch entry.availability {
        case .lockedAskRequired:
            phase = .rejected(attempt: 1)
        case .readyAlwaysAllow, .readyLanDirect:
            phase = .connected(.directFromDevicesList(deviceName: entry.name, availability: entry.availability))
        }
    }

    @MainActor
    private func cancelActiveRetry() {
        activeRetryTask?.cancel(); activeRetryTask = nil; activeRetryToken = nil
    }
}

// MARK: - Surface 4: Device Removal Immutable Plan State Machine

@Observable
final class RemoteAccessDeviceRemovalState {
    enum Phase: Equatable, Sendable {
        case preflight
        case submitting(planVersion: String)
        case impactChanged(stalePlanVersion: String)
        case removed(retiredPlanVersion: String)
        case canceled(afterImpactChange: Bool)
    }

    var target: RemoteAccessRemovalPlanTarget
    var phase: Phase
    var acknowledgedUnknownRealtime: Bool = false
    private(set) var encounteredImpactChange: Bool
    let responder: RemoteAccessPrototypeResponder
    let refreshedTarget: RemoteAccessRemovalPlanTarget

    init(
        target: RemoteAccessRemovalPlanTarget = .initialOffline(),
        phase: Phase = .preflight,
        responder: RemoteAccessPrototypeResponder = .interactiveDefault(),
        refreshedTarget: RemoteAccessRemovalPlanTarget = .refreshedAfterImpactChange()
    ) {
        self.target = target; self.phase = phase
        if case .impactChanged = phase { self.encounteredImpactChange = true } else { self.encounteredImpactChange = false }
        self.responder = responder; self.refreshedTarget = refreshedTarget
    }

    var isImpactChanged: Bool {
        if case .impactChanged = phase { return true }
        return false
    }

    var canConfirmRemoval: Bool {
        guard phase == .preflight else { return false }
        return target.canConfirmRemoval(acknowledgedUnknown: acknowledgedUnknownRealtime, impactChanged: false)
    }

    @discardableResult
    func tapSubmitRemoval() -> Bool {
        guard canConfirmRemoval else { return false }
        let submittedVersion = target.planVersion
        phase = .submitting(planVersion: submittedVersion)
        let serverVersion = responder.serverPlanVersionForSubmission(submittedVersion)
        if serverVersion != submittedVersion {
            encounteredImpactChange = true
            phase = .impactChanged(stalePlanVersion: submittedVersion)
            return false
        }
        phase = .removed(retiredPlanVersion: submittedVersion)
        return true
    }

    func tapRefreshPlan() {
        target = refreshedTarget
        acknowledgedUnknownRealtime = false
        phase = .preflight
    }

    func tapCancel() {
        if case .removed = phase { return }
        phase = .canceled(afterImpactChange: encounteredImpactChange)
    }
}

// MARK: - Surface 5: First-Login Metrics Onboarding State Machine

@Observable
final class RemoteAccessMetricsOnboardingState {
    enum Decision: Equatable, Sendable { case undecided, enabledLiveOnly, keptOff }

    var liveMetricsEnabled: Bool = false
    var cloudSnapshotUploadEnabled: Bool = false
    var decision: Decision = .undecided

    @discardableResult
    func enableQuietCompanionMonitoring() -> Bool {
        guard decision == .undecided else { return false }
        liveMetricsEnabled = true
        cloudSnapshotUploadEnabled = false
        decision = .enabledLiveOnly
        return true
    }

    @discardableResult
    func keepOffForNow() -> Bool {
        guard decision == .undecided else { return false }
        liveMetricsEnabled = false
        cloudSnapshotUploadEnabled = false
        decision = .keptOff
        return true
    }
}

// MARK: - Surface 6: Menu-Bar Active Remote Access Roster State Machine

@Observable
final class RemoteAccessMenuBarRosterState {
    enum PrototypeDrawer: Equatable, Sendable { case auditLog, remoteAccessSettings }

    let clock: RemoteAccessPrototypeClockSource
    let responder: RemoteAccessPrototypeResponder
    var entries: [RemoteAccessActiveEntry]
    var isPopoverOpen: Bool = true
    var disconnectingIDs: Set<String> = []
    var failedDisconnectIDs: Set<String> = []
    var activeDrawer: PrototypeDrawer?
    let auditLogEntries: [RemoteAccessAuditLogEntry]
    let localPolicyEntries: [RemoteAccessLocalPolicyEntry]
    private var disconnectAttempts: [String: Int] = [:]

    init(
        entries: [RemoteAccessActiveEntry]? = nil,
        clock: RemoteAccessPrototypeClockSource = .fixed(),
        responder: RemoteAccessPrototypeResponder = .interactiveDefault(),
        auditLogEntries: [RemoteAccessAuditLogEntry] = RemoteAccessAuditLogEntry.previewEntries,
        localPolicyEntries: [RemoteAccessLocalPolicyEntry] = RemoteAccessLocalPolicyEntry.previewPolicies
    ) {
        self.clock = clock; self.responder = responder
        self.entries = entries ?? RemoteAccessActiveEntry.previewRoster(anchorNow: clock.now)
        self.auditLogEntries = auditLogEntries; self.localPolicyEntries = localPolicyEntries
    }

    var now: Date { clock.now }
    var showsMenuBarIndicator: Bool { !entries.isEmpty }

    func togglePopover() { isPopoverOpen.toggle() }

    /// Unified button & test disconnect entrypoint: enters `.disconnecting` immediately
    /// (non-optimistic) and awaits completion via `responder.performDisconnect`.
    @MainActor
    @discardableResult
    func tapDisconnect(accessID: String) -> Task<Void, Never>? {
        guard entries.contains(where: { $0.id == accessID }), !disconnectingIDs.contains(accessID) else { return nil }
        failedDisconnectIDs.remove(accessID)
        disconnectingIDs.insert(accessID)
        let attempt = (disconnectAttempts[accessID] ?? 0) + 1
        disconnectAttempts[accessID] = attempt

        return Task { @MainActor [weak self] in
            guard let self else { return }
            let succeeded: Bool
            do {
                succeeded = try await self.responder.performDisconnect(accessID, attempt)
            } catch {
                self.disconnectingIDs.remove(accessID)
                if !Task.isCancelled, self.entries.contains(where: { $0.id == accessID }) {
                    self.failedDisconnectIDs.insert(accessID)
                }
                return
            }
            guard !Task.isCancelled else {
                self.disconnectingIDs.remove(accessID)
                return
            }
            self.disconnectingIDs.remove(accessID)
            if succeeded {
                self.failedDisconnectIDs.remove(accessID)
                self.entries.removeAll { $0.id == accessID }
            } else if self.entries.contains(where: { $0.id == accessID }) {
                self.failedDisconnectIDs.insert(accessID)
            }
        }
    }

    @MainActor
    @discardableResult
    func tapDisconnectAll() -> [String: Task<Void, Never>] {
        var tasks: [String: Task<Void, Never>] = [:]
        for entry in entries {
            if let task = tapDisconnect(accessID: entry.id) {
                tasks[entry.id] = task
            }
        }
        return tasks
    }

    func toggleDrawer(_ drawer: PrototypeDrawer) {
        activeDrawer = activeDrawer == drawer ? nil : drawer
    }
}
