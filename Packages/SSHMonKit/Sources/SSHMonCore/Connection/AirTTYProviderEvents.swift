import Foundation
import os

/// Unlike public SSE entries, these messages have no cursor and cannot enter a snapshot.
enum AirTTYProviderEvent: Sendable {
    struct Selection: Decodable, Sendable {
        let flightID: String
        let attemptID: String
        let requestIDs: [String]
        enum CodingKeys: String, CodingKey {
            case flightID = "flightId", attemptID = "attemptId", requestIDs = "requestIds"
        }
    }

    case credential(AirTTYCredentialPrompt)
    case interactive(AirTTYPrompt, Selection)
    case closed(AirTTYPromptClosedEvent)
    case result(AirTTYAuthResult)

    init(event: String, data: Data) throws {
        let decoder = AirTTYConnectionJSON.makeDecoder()
        switch event {
        case "prompt":
            struct Header: Decodable { let kind: String }
            if try decoder.decode(Header.self, from: data).kind == "credential" {
                self = .credential(try decoder.decode(AirTTYCredentialPrompt.self, from: data))
            } else {
                self = .interactive(try decoder.decode(AirTTYPrompt.self, from: data),
                                    try decoder.decode(Selection.self, from: data))
            }
        case "promptClosed":
            self = .closed(try decoder.decode(AirTTYPromptClosedEvent.self, from: data))
        case "authResult":
            self = .result(try decoder.decode(AirTTYAuthResult.self, from: data))
        default:
            throw AirTTYConnectionHTTP.protocolError("Missing public SSE cursor")
        }
    }
}

/// The request owner supplies a live snapshot check and an endpoint-scoped reader.
/// These closures are kept out of ConnectionEventState and its observer buffers.
struct AirTTYProviderRequest: Sendable {
    let epoch: String
    let target: AirTTYConnectionTarget
    let snapshot: AirTTYAuthSnapshot
    let context: AirTTYConnectionRequestContext
    let interactive: Bool
    let isCurrent: @Sendable () -> Bool
    let read: @Sendable (AirTTYCredentialPrompt, AirTTYConnectionRequestContext) async -> AirTTYCredentialAnswer.Result
    let accepted: @Sendable (String, Int) -> Void

    var actionID: String? = nil
    var passwordOverride = false
    var cancel: @Sendable () -> Void = {}

    func read(_ prompt: AirTTYCredentialPrompt, recovering: Bool) async -> AirTTYCredentialAnswer.Result {
        let readContext = interactive && !recovering ? context :
            AirTTYConnectionRequestContext(source: .background, owner: context.owner)
        return await read(prompt, readContext)
    }

    private var recordID: String { target.serverID.isEmpty ? actionID ?? "" : target.serverID }

    var valid: Bool { snapshot.binding.matchesTarget(target) && isCurrent() }

    func matches(_ prompt: AirTTYPrompt) -> Bool {
        guard interactive, prompt.serverID == recordID else { return false }
        // Interactive prompts identify the endpoint by jump index (nil for the target).
        return prompt.jumpHop.map { snapshot.binding.jumpHops.indices.contains($0) } ?? true
    }

    func rejection(_ prompt: AirTTYCredentialPrompt) -> AirTTYCredentialAnswer.Result? {
        let endpoint = prompt.endpoint
        let binding = snapshot.binding
        guard prompt.serverID == recordID, !target.local,
              !prompt.need.isEmpty, Set(prompt.need).count == prompt.need.count else { return .unavailable }
        let declaration: AirTTYEndpointAuthDeclaration
        let revision: String?
        // ssh_config resolution can change host, port and username after the snapshot was issued.
        switch endpoint.role {
        case "target":
            guard endpoint.index == binding.jumpHops.count, endpoint.recordID == recordID else { return .unavailable }
            declaration = binding.declaration
            revision = snapshot.revisions.target
        case "transit":
            guard binding.jumpHops.indices.contains(endpoint.index) else { return .unavailable }
            let hop = binding.jumpHops[endpoint.index]
            guard endpoint.recordID == hop.id else { return .unavailable }
            declaration = hop.declaration
            revision = snapshot.revisions.hops[hop.id]
        default:
            return .unavailable
        }
        guard revision == prompt.credentialRevision, valid else { return .stale }
        for need in prompt.need {
            let allowed: Bool = switch need {
            case .password: (passwordOverride && endpoint.role == "target") || ["password", "automatic"].contains(declaration.authMethod)
            case .privateKey: declaration.inlineIdentity?.kind == .privateKey
            case .passphrase: declaration.inlineIdentity?.kind == .privateKey ||
                declaration.privateKeyPath != nil || declaration.identityFiles?.isEmpty == false
            case .certificatePEM: declaration.inlineIdentity?.hasCertificate == true
            case .externalKeyCertificates: declaration.externalKeys?.contains { $0.certificateFingerprint != nil } == true
            }
            guard allowed else { return .unavailable }
        }
        return nil
    }
}

extension AirTTYCredentialAnswer.Result {
    func restricted(to prompt: AirTTYCredentialPrompt, declaration: AirTTYEndpointAuthDeclaration) -> Self {
        guard case .available(let materials) = self else { return self }
        var remaining = Set(prompt.need)
        for material in materials {
            let kind: AirTTYCredentialPrompt.Need
            switch material {
            case .password: kind = .password
            case .privateKey: kind = .privateKey
            case .passphrase: kind = .passphrase
            case .certificatePEM: kind = .certificatePEM
            case .externalKeyCertificates(let values):
                let refs = (declaration.externalKeys ?? []).filter { $0.certificateFingerprint != nil }.map(\.keyRef)
                guard !values.isEmpty, Set(values.keys).isSubset(of: refs) else { return .unavailable }
                kind = .externalKeyCertificates
            }
            guard remaining.remove(kind) != nil else { return .unavailable }
        }
        return remaining.isEmpty ? self : .unavailable
    }
}

enum AirTTYProviderActivity: Hashable, Sendable {
    case pty(String)
    case stream(String)
    case forwards(String)
}

/// Scoped to one ConnectionEventStore. Only prompt identities survive a submitted answer.
struct AirTTYProviderRegistry {
    struct Candidate {
        let requestID: String
        let flightID: String
        let attemptID: String
        let index: Int
        let epoch: String
        let version: String
        var confirmation = AirTTYAuthorizationConfirmation()
        let active = OSAllocatedUnfairLock(initialState: true)
        let submitted = OSAllocatedUnfairLock(initialState: false)

        func end() { active.withLock { $0 = false } }
        func discard() { end(); confirmation.finish(nil) }
    }

    private var activities: [AirTTYProviderActivity: String] = [:]
    private var requests: [String: AirTTYProviderRequest] = [:]
    private var candidates: [String: Candidate] = [:]
    private var reads: [String: (requestID: String, task: Task<Void, Never>)] = [:]

    mutating func register(_ id: String, request: AirTTYProviderRequest) throws {
        guard !id.isEmpty, requests[id] == nil, request.valid else { throw CancellationError() }
        requests[id] = request
    }

    mutating func bind(_ activity: AirTTYProviderActivity, to id: String?) -> Set<String> {
        let previous = activities[activity]
        activities[activity] = id.flatMap { requests[$0] == nil ? nil : $0 }
        guard let previous, previous != id else { return [] }
        return finish(previous)
    }

    func retained(_ id: String) -> Bool { activities.values.contains(id) }

    func resumeID(_ sessionID: String, target: AirTTYConnectionTarget) -> String? {
        guard let id = activities[.pty(sessionID)], let request = requests[id],
              request.snapshot.binding.matchesTarget(target), request.valid else { return nil }
        return id
    }

    mutating func changeEpoch(to epoch: String) -> Set<String> {
        var prompts = Set<String>()
        for (id, request) in requests where request.epoch != epoch {
            prompts.formUnion(finish(id))
        }
        return prompts
    }

    func pendingConfirmation(_ id: String, _ confirmation: AirTTYAuthorizationConfirmation) -> Bool {
        candidates.values.contains { $0.requestID == id && $0.confirmation === confirmation }
    }

    func submitted(_ id: String) -> [String] {
        candidates.compactMap { prompt, candidate in
            candidate.requestID == id && candidate.submitted.withLock({ $0 }) ? prompt : nil
        }
    }

    func retainedCandidate(_ prompt: String) -> Bool {
        guard let candidate = candidates[prompt] else { return false }
        return retained(candidate.requestID)
    }

    mutating func finish(_ id: String, awaitingResult: Bool = false) -> Set<String> {
        activities = activities.filter { $0.value != id }
        requests.removeValue(forKey: id)?.cancel()
        let ids = Set(candidates.compactMap { $0.value.requestID == id ? $0.key : nil })
        for promptID in ids {
            if awaitingResult, let candidate = candidates[promptID], candidate.submitted.withLock({ $0 }) {
                candidate.end()
            } else {
                candidates.removeValue(forKey: promptID)?.discard()
            }
        }
        for (promptID, work) in reads where work.requestID == id { cancelRead(promptID) }
        return ids
    }

    mutating func invalidate(_ versions: Set<String>?) -> Set<String> {
        var ids = Set<String>()
        for (id, request) in requests where versions?.contains(request.snapshot.configVersion) ?? true {
            request.cancel()
            ids.formUnion(finish(id))
        }
        for (id, candidate) in candidates where versions?.contains(candidate.version) ?? true {
            candidates.removeValue(forKey: id)?.discard()
        }
        return ids
    }

    mutating func disconnect() {
        for work in reads.values { work.task.cancel() }
        reads.removeAll()
        for candidate in candidates.values { candidate.discard() }
        candidates.removeAll()
    }

    mutating func expire(_ promptID: String) {
        candidates.removeValue(forKey: promptID)?.discard()
    }

    mutating func closed(_ event: AirTTYPromptClosedEvent) {
        cancelRead(event.promptID)
        candidates[event.promptID]?.end()
        if event.reason != .answered { candidates.removeValue(forKey: event.promptID)?.discard() }
    }

    func answerGate(for prompt: AirTTYPrompt, answer: AirTTYPromptAnswer, epoch: String) throws -> AirTTYWriteGate {
        guard let candidate = candidates[prompt.id], let request = requests[candidate.requestID],
              request.epoch == epoch, request.valid, answer.promptID == nil || answer.promptID == prompt.id
        else { throw CancellationError() }
        let password = prompt.kind == .password && answer.accepted && answer.secret != nil
        return {
            try Task.checkCancellation()
            guard request.valid, candidate.active.withLock({ $0 }) else { throw CancellationError() }
            if password { candidate.submitted.withLock { $0 = true } }
        }
    }

    private mutating func cancelRead(_ id: String) {
        reads.removeValue(forKey: id)?.task.cancel()
    }

    func confirmation(_ id: String) -> AirTTYAuthorizationConfirmation? { candidates[id]?.confirmation }

    mutating func select(_ prompt: AirTTYPrompt, selection: AirTTYProviderEvent.Selection,
                         epoch: String) -> AirTTYProviderRequest? {
        guard candidates[prompt.id] == nil, !prompt.id.isEmpty, !selection.flightID.isEmpty, !selection.attemptID.isEmpty else { return nil }
        for id in selection.requestIDs {
            guard let request = requests[id], request.epoch == epoch, request.valid, request.matches(prompt) else { continue }
            candidates[prompt.id] = Candidate(requestID: id, flightID: selection.flightID,
                attemptID: selection.attemptID, index: prompt.jumpHop ?? request.snapshot.binding.jumpHops.count,
                epoch: epoch, version: request.snapshot.configVersion)
            return request
        }
        return nil
    }

    mutating func confirm(_ result: AirTTYAuthResult, epoch: String) {
        for endpoint in result.endpoints {
            guard let candidate = candidates[endpoint.promptID], candidate.flightID == result.flightID,
                  candidate.attemptID == result.attemptID, candidate.index == endpoint.index,
                  candidate.epoch == epoch else { continue }
            let request = requests[candidate.requestID]
            candidates.removeValue(forKey: endpoint.promptID)?.end()
            if endpoint.passwordAccepted && candidate.submitted.withLock({ $0 }) && request?.valid != false {
                candidate.confirmation.finish(endpoint)
                request?.accepted(endpoint.promptID, endpoint.index)
            } else {
                candidate.confirmation.finish(nil)
            }
        }
    }

    mutating func pull(_ prompt: AirTTYCredentialPrompt, epoch: String, http: AirTTYConnectionHTTP) {
        let id = prompt.promptID
        guard !id.isEmpty, reads[id] == nil else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var selected: (String, AirTTYProviderRequest)?
        var rejection = AirTTYCredentialAnswer.Result.unavailable
        if !prompt.flightID.isEmpty, !prompt.attemptID.isEmpty {
            for requestID in prompt.requestIDs {
                guard let request = requests[requestID], request.epoch == epoch else { continue }
                if let failure = request.rejection(prompt) {
                    if case .stale = failure { rejection = .stale }
                    continue
                }
                selected = (requestID, request)
                break
            }
        }
        if let (requestID, request) = selected, prompt.need.contains(.password) {
            candidates[id] = Candidate(requestID: requestID, flightID: prompt.flightID,
                                       attemptID: prompt.attemptID, index: prompt.endpoint.index,
                epoch: epoch, version: request.snapshot.configVersion)
            if prompt.endpoint.role == "target", let confirmation = request.context.confirmation {
                candidates[id]?.confirmation = confirmation
            }
        }
        // A retained PTY, stream or forward can outlive the foreground action that opened it.
        let recovering = selected.map { retained($0.0) } ?? false
        let candidate = candidates[id]
        // Never block the SSE reader on keychain IO. Closure and cancellation messages must still drain.
        let task = Task { [selected, rejection] in
            let read = Task {
                guard let (_, request) = selected else { return rejection }
                guard !Task.isCancelled, request.valid else { return .stale }
                let result = await request.read(prompt, recovering: recovering)
                guard request.valid else { return .stale }
                let binding = request.snapshot.binding
                let declaration = prompt.endpoint.role == "target" ? binding.declaration :
                    binding.jumpHops[prompt.endpoint.index].declaration
                return result.restricted(to: prompt, declaration: declaration)
            }
            let timeout = Task {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                read.cancel()
            }
            defer { timeout.cancel() }
            let result = await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard !Task.isCancelled, remaining > .zero else { return }
            let answer = AirTTYCredentialAnswer(promptID: id, result: result)
            // No retry. The same provider may receive a fresh delivery after reconnect.
            try? await http.empty("POST", AirTTYConnectionHTTP.path("/prompts/\(AirTTYConnectionHTTP.segment(id))"),
                body: AirTTYConnectionJSON.makeEncoder().encode(answer),
                timeout: Double(remaining.components.attoseconds) / 1e18 + Double(remaining.components.seconds),
                beforeWrite: {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < deadline else { throw CancellationError() }
                    if case .available = result {
                        guard selected?.1.valid == true else { throw CancellationError() }
                        candidate?.submitted.withLock { $0 = true }
                    }
                })
        }
        // Unmatched prompts hold no request or material, and may never receive a close.
        if let selected { reads[id] = (selected.0, task) }
    }
}
