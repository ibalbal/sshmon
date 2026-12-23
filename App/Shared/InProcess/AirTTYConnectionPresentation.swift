import Foundation
import Observation
import os
import SSHMonCore
#if os(macOS)
import SSHMonSSHMac
#endif

@MainActor
@Observable
final class AirTTYConnectionPresentation {
    static let shared = AirTTYConnectionPresentation()

    struct OpenFailure: Identifiable {
        let id = UUID()
        let error: AirTTYConnError
        let host: String
        let username: String
        let owner: UUID?
    }

    enum Sheet: Identifiable {
        enum ID: Hashable {
            case prompt(AirTTYPromptPresenter.Item.ID)
            case failure(UUID)
            case requests(UUID)
        }

        case prompt(AirTTYPromptPresenter.Item)
        case failure(OpenFailure)
        case requests(UUID)

        var id: ID {
            switch self {
            case .prompt(let item): .prompt(item.id)
            case .failure(let failure): .failure(failure.id)
            case .requests(let id): .requests(id)
            }
        }

        var owner: UUID? {
            switch self {
            case .prompt(let item): item.owner
            case .failure(let failure): failure.owner
            case .requests: nil
            }
        }
    }

    private struct Surface {
        let id: UUID
        let owner: UUID?
    }

    private static let logger = Logger(subsystem: "com.airtty", category: "authentication")

    private var presenter = AirTTYPromptPresenter()
    private var surfaces: [Surface] = []
    private var failures: [OpenFailure] = []
    private var requestsSheetID: UUID?
    private(set) var availability: AirTTYConnectionStatus = .loading
    private(set) var answering: AirTTYPromptPresenter.Item.ID?
    private(set) var responseError: String?
    private(set) var passwordSaveFailed = false
    @ObservationIgnored private var client: ConnectionClient?
    @ObservationIgnored private var registryObserver: UUID?
    @ObservationIgnored private var observationID = UUID()
    @ObservationIgnored private var answers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var observer: Task<Void, Never>?
    @ObservationIgnored private(set) var bindingRegistry: AirTTYCredentialBindingRegistry?
    /// Resolved one-time password save transactions (saved or destroyed): an observable completion signal.
    private(set) var resolvedPasswordSaves = 0
    @ObservationIgnored private var passwordCommitter: (any AirTTYConfirmedPasswordCommitter)?

    var presentation: AirTTYPromptPresenter.Presentation { presenter.presentation }
    func canRememberPassword(for item: AirTTYPromptPresenter.Item) -> Bool {
        guard item.credentialRef != nil, item.snapshot != nil, item.confirmation != nil else { return false }
        return passwordCommitter?.canCommitConfirmedPasswords == true
    }

    func observe(
        _ client: ConnectionClient,
        bindingRegistry: AirTTYCredentialBindingRegistry? = nil,
        passwordCommitter: (any AirTTYConfirmedPasswordCommitter)? = nil
    ) {
        if let previous = self.client { stopObserving(previous) }
        let token = observationID
        self.client = client
        self.passwordCommitter = passwordCommitter
        self.bindingRegistry = bindingRegistry
        // Every retired configuration snapshot (edit, delete, account switch) invalidates active provider requests on this client.
        if let bindingRegistry { registryObserver = client.bindCredentialRegistry(bindingRegistry) }
        observer = Task { [weak self] in
            for await state in await client.events.updates() {
                guard let self, token == observationID, !Task.isCancelled else { return }
                switch state.link {
                case .up: availability = .empty
                case .down:
                    if availability != .loading { availability = .offline }
                }
                let previousPrompt = presentation.current?.id
                presenter.update(state)
                if previousPrompt != presentation.current?.id {
                    answering = nil
                    responseError = nil
                }
            }
        }
    }

    /// Ends the observation started by `observe(client)` and returns to the unobserved state: no client, no
    /// binding registry, no prompts. A scoped observer (an isolated fixture service) must call this when it tears
    /// the client down so the shared presentation never keeps a registry that names only its own records.
    func stopObserving(_ client: ConnectionClient) {
        guard self.client === client else { return }
        observationID = UUID()
        if let registryObserver { bindingRegistry?.removeRetirementObserver(registryObserver) }
        registryObserver = nil
        for task in answers.values { task.cancel() }
        answers.removeAll()
        observer?.cancel()
        observer = nil
        self.client = nil
        bindingRegistry = nil
        passwordCommitter = nil
        presenter = AirTTYPromptPresenter()
        answering = nil
        responseError = nil
        availability = .loading
    }

    func activateSurface(_ id: UUID, owner: UUID?) {
        deactivateSurface(id)
        surfaces.append(Surface(id: id, owner: owner))
    }

    func deactivateSurface(_ id: UUID) {
        surfaces.removeAll { $0.id == id }
    }

    func sheet(on surfaceID: UUID) -> Sheet? {
        let sheet = presentation.current.map(Sheet.prompt) ??
            failures.first.map(Sheet.failure) ?? requestsSheetID.map(Sheet.requests)
        guard let sheet else { return nil }
        let matching = sheet.owner.flatMap { owner in surfaces.last { $0.owner == owner } }
        return (matching ?? surfaces.last)?.id == surfaceID ? sheet : nil
    }

    func review(owner: UUID? = nil) {
        requestsSheetID = nil
        presenter.beginReview(owner: owner)
    }

    func openRequests() { requestsSheetID = UUID() }

    func serviceUnavailable() { availability = .offline }

    func dismiss(_ sheet: Sheet) {
        switch sheet {
        case .prompt(let item):
            // A dismissal callback for a removed sheet must never affect its successor.
            guard item.id == presentation.current?.id else { return }
            presenter.deferCurrent()
            responseError = nil
        case .failure(let failure):
            failures.removeAll { $0.id == failure.id }
        case .requests(let id):
            if requestsSheetID == id { requestsSheetID = nil }
        }
    }

    func reportOpenFailure(_ error: AirTTYConnError, host: String, username: String = "", owner: UUID? = nil) {
        switch error.code {
        case .policyDenied, .hostKeyRevoked, .authFailed, .authRequired:
            failures.append(OpenFailure(error: error, host: host, username: username, owner: owner))
        default:
            break
        }
    }

    func acknowledgePasswordSaveFailure() { passwordSaveFailed = false }

    func sign(_ item: AirTTYPromptPresenter.Item) async {
        guard item.id == presentation.current?.id else { return }
        let token = observationID
        #if os(macOS)
        if let signRequest = item.prompt.signRequest,
           signRequest.isValid,
           item.prompt.keyRef == nil || item.prompt.keyRef?.lowercased() == signRequest.keyRef.lowercased() {
            let target = item.target
            let jumpHop = item.prompt.jumpHop
            do {
                let model = passwordCommitter as? AppModel
                let servers = model?.servers ?? []
                let store = model?.enclaveStore(for: signRequest.keyRef, interactive: true)
                let signature = try await Task.detached {
                    try AirTTYMacCredentials.signExternalRequest(
                        signRequest,
                        target: target,
                        jumpHop: jumpHop,
                        servers: servers,
                        allowUserInteraction: true,
                        credentialStore: store
                    )
                }.value
                guard !Task.isCancelled, observationID == token else { return }
                answer(.init(promptID: item.prompt.id, accepted: true, secret: signature), for: item)
                return
            } catch {
                Self.logger.error("External authentication could not complete: \(String(reflecting: type(of: error)), privacy: .public)")
            }
        }
        #endif
        guard !Task.isCancelled, observationID == token, item.id == presentation.current?.id else { return }
        responseError = AirTTYConnectionText.string("authentication.responseFailed")
    }

    func answer(_ answer: AirTTYPromptAnswer, for item: AirTTYPromptPresenter.Item) {
        guard let client, item.id == presentation.current?.id, answering != item.id else { return }
        guard item.prompt.requiresAnswer else {
            dismiss(.prompt(item))
            return
        }
        answering = item.id
        responseError = nil
        // K9-2 / K9-8: the candidate is held only by this answer's save transaction, bound to the snapshot of the
        // operation that issued the prompt (never rebuilt from the current registry).
        let saveTransaction = AirTTYPasswordSaveTransaction(
            password: answer.accepted && answer.remember == true && item.prompt.kind == .password ? answer.secret : nil,
            reference: item.credentialRef, target: item.target, jumpHop: item.prompt.jumpHop, snapshot: item.snapshot
        )
        let id = UUID(), token = observationID
        answers[id] = Task { [weak self] in
            defer {
                self?.answers[id] = nil
                saveTransaction?.destroy()
            }
            let state = await client.events.current
            guard !Task.isCancelled, self?.observationID == token else { return }
            guard state.link == .up(epoch: item.id.epoch), state.prompts[item.prompt.id] == item.prompt else {
                if self?.answering == item.id { self?.answering = nil }
                if let saveTransaction { self?.resolvePasswordSave(saveTransaction, .discard) }
                return
            }
            do {
                try await client.respond(promptID: item.prompt.id, answer)
            } catch {
                guard let self, observationID == token else { return }
                if let saveTransaction { resolvePasswordSave(saveTransaction, .discard) }
                guard presentation.current?.id == item.id else { return }
                answering = nil
                responseError = AirTTYConnectionText.string("authentication.responseFailed")
                Self.logger.error("Authentication response failed: \(String(reflecting: type(of: error)), privacy: .public)")
                return
            }
            guard let saveTransaction else { return }
            let outcome = await item.confirmation?.result()
            let latest = await client.events.current
            guard let self, observationID == token, !Task.isCancelled else { return }
            let confirmation = AirTTYPromptPresenter.passwordConfirmation(for: item, in: latest, outcome: outcome)
            resolvePasswordSave(saveTransaction, confirmation == .confirmed ? .confirmed : .discard)
        }
    }

    /// Only a platform committer can publish material with its record revision.
    func resolvePasswordSave(
        _ transaction: AirTTYPasswordSaveTransaction, _ confirmation: AirTTYPromptPresenter.PasswordConfirmation
    ) {
        guard confirmation != .waiting else { return }
        defer { resolvedPasswordSaves += 1 }
        do {
            let outcome = try transaction.resolve(confirmation) { password in
                guard let passwordCommitter else { return .discarded }
                return try passwordCommitter.commitConfirmedPassword(password, transaction: transaction)
            }
            if confirmation == .confirmed, outcome == .discarded {
                Self.logger.info("Discarded stale password confirmation after the authentication snapshot changed")
            }
        } catch {
            passwordSaveFailed = true
            Self.logger.error("Authenticated password could not be saved: \(String(reflecting: type(of: error)), privacy: .public)")
        }
    }

}

/// Platform-constrained entry for a password the user asked to remember after a confirmed authentication.
/// The implementation re-verifies the binding and commits a fresh credential revision (iOS `FleetStore`).
@MainActor
protocol AirTTYConfirmedPasswordCommitter: AnyObject {
    var canCommitConfirmedPasswords: Bool { get }
    /// Verifies `transaction.snapshot` and commits `password` as a new revision; `.discarded` when it no longer holds.
    func commitConfirmedPassword(
        _ password: String, transaction: AirTTYPasswordSaveTransaction
    ) throws -> AirTTYVerifiedCredentialWrite
}
