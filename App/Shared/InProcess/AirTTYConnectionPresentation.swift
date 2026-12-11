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
    @ObservationIgnored private var observer: Task<Void, Never>?
    private var credentialStore: any AirTTYCredentialStore = AirTTYCredentials.store

    var presentation: AirTTYPromptPresenter.Presentation { presenter.presentation }
    func canRememberPassword(for item: AirTTYPromptPresenter.Item) -> Bool {
        item.credentialRef != nil && credentialStore.isAvailable
    }

    func observe(
        _ client: ConnectionClient,
        credentialStore: any AirTTYCredentialStore = AirTTYCredentials.store
    ) {
        guard self.client !== client else { return }
        observer?.cancel()
        self.client = client
        self.credentialStore = credentialStore
        observer = Task { [weak self] in
            for await state in await client.events.updates() {
                guard let self else { return }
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
        #if os(macOS)
        let keys: [AirTTYExternalKeySpec]?
        if let hop = item.prompt.jumpHop, let chain = item.target?.jumpChain, chain.indices.contains(hop) {
            keys = chain[hop].externalKeys
        } else {
            keys = item.target?.externalKeys
        }
        if let reference = item.prompt.keyRef, reference.hasPrefix("se://"),
           keys?.contains(where: { $0.keyRef == reference }) == true {
            do {
                let challenge = item.prompt.promptText
                let signature = try await Task.detached {
                    try SecureEnclaveKeyManager.shared.signSSHChallenge(
                        keyURI: reference, challengeBase64: challenge, credentialStore: nil
                    )
                }.value
                guard !Task.isCancelled else { return }
                answer(.init(promptID: item.prompt.id, accepted: true, secret: signature), for: item)
                return
            } catch {
                Self.logger.error("External authentication could not complete: \(String(reflecting: type(of: error)), privacy: .public)")
            }
        }
        #endif
        guard !Task.isCancelled, item.id == presentation.current?.id else { return }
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
        let password = answer.accepted && answer.remember == true && item.prompt.kind == .password ? answer.secret : nil
        Task { [weak self] in
            // Subscribe before submitting. A fast connection may publish connected before HTTP returns.
            let updates = await client.events.updates()
            let state = await client.events.current
            guard state.link == .up(epoch: item.id.epoch), state.prompts[item.prompt.id] == item.prompt else {
                if self?.answering == item.id { self?.answering = nil }
                return
            }
            do {
                try await client.respond(promptID: item.prompt.id, answer)
            } catch {
                guard let self, presentation.current?.id == item.id else { return }
                answering = nil
                responseError = AirTTYConnectionText.string("authentication.responseFailed")
                Self.logger.error("Authentication response failed: \(String(reflecting: type(of: error)), privacy: .public)")
                return
            }
            guard let password, !password.isEmpty, let reference = item.credentialRef else { return }
            for await state in updates {
                guard let self, self.client === client else { return }
                switch AirTTYPromptPresenter.passwordConfirmation(for: item, in: state) {
                case .waiting:
                    continue
                case .discard:
                    return
                case .confirmed:
                    saveConfirmedPassword(password, for: reference)
                    return
                }
            }
        }
    }
    func saveConfirmedPassword(_ password: String, for reference: AirTTYCredentialRef) {
        do {
            try credentialStore.save(password: password, for: reference)
        } catch {
            passwordSaveFailed = true
            Self.logger.error("Authenticated password could not be saved: \(String(reflecting: type(of: error)), privacy: .public)")
        }
    }

}
