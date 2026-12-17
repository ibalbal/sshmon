import Foundation

extension ConnectionEventStore {
    func registerProviderRequest(_ id: String, request: AirTTYProviderRequest) throws {
        guard activeProviderEpoch == request.epoch else { throw CancellationError() }
        try provider.register(id, request: request)
    }

    func bindProvider(_ activity: AirTTYProviderActivity, to id: String?) {
        removeProviderPrompts(provider.bind(activity, to: id))
    }

    func resumeProvider(_ sessionID: String, target: AirTTYConnectionTarget) async throws -> String? {
        guard provider.resumeID(sessionID, target: target) != nil else { return nil }
        // netd accepts the participant only after the provider subscription commits.
        _ = try await providerEpoch()
        return provider.resumeID(sessionID, target: target)
    }

    func completeProviderOpen(_ id: String, success: Bool, confirmation: AirTTYAuthorizationConfirmation?) {
        guard success, provider.retained(id) else {
            finishProviderRequest(id, success: success, confirmation: confirmation)
            return
        }
        confirmOpening(id, confirmation)
    }

    func finishProviderRequest(_ id: String, success: Bool = false, confirmation: AirTTYAuthorizationConfirmation? = nil) {
        // The response and authResult travel on different sockets. Drop the source immediately,
        // retaining only submitted candidate IDs and their one-shot confirmation for late SSE.
        removeProviderPrompts(provider.finish(id, awaitingResult: success))
        confirmOpening(id, confirmation)
    }

    private func confirmOpening(_ id: String, _ confirmation: AirTTYAuthorizationConfirmation?) {
        if let confirmation, !provider.pendingConfirmation(id, confirmation) { confirmation.finish(nil) }
        for prompt in provider.submitted(id) { scheduleExpiry(prompt) }
    }

    func scheduleExpiry(_ prompt: String) {
        guard let confirmation = provider.confirmation(prompt) else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            await self?.expireCandidate(prompt, confirmation)
        }
    }

    public func invalidateProviderRequests(_ versions: Set<String>? = nil) {
        removeProviderPrompts(provider.invalidate(versions))
    }

    func removeProviderPrompts(_ ids: Set<String>) {
        guard !ids.isDisjoint(with: current.prompts.keys) else { return }
        var state = current
        for id in ids {
            state.prompts[id] = nil
            state.directedRequests[id] = nil
        }
        replace(with: state)
    }

    func answerGate(_ id: String, answer: AirTTYPromptAnswer) throws -> AirTTYWriteGate {
        guard case .up(let epoch) = current.link, let prompt = current.prompts[id] else { throw CancellationError() }
        return try provider.answerGate(for: prompt, answer: answer, epoch: epoch)
    }

    private func expireCandidate(_ id: String, _ confirmation: AirTTYAuthorizationConfirmation) {
        if provider.confirmation(id) === confirmation { provider.expire(id) }
    }
}
