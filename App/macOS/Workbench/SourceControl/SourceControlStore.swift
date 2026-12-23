import Foundation
import Observation
import SSHMonCore
import SSHMonSSHMac

/// Shared dependencies. Each window owns its repository selection, drafts and pending confirmations.
@MainActor
final class SourceControlStore {
    fileprivate let git: any GitSourceControlRunning
    private var indexes: [URL: RepositoryIndex] = [:]
    let github: any GitHubCLIRunning
    let sleeper: @Sendable (TimeInterval) async throws -> Void

    init(
        git: any GitSourceControlRunning = SourceControlRunnerFactory.makeGitRunner(),
        github: any GitHubCLIRunning = SourceControlRunnerFactory.makeGitHubRunner(),
        sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.git = git
        self.github = github
        self.sleeper = sleeper
    }

    fileprivate func index(for url: URL) -> RepositoryIndex {
        let key = url.standardizedFileURL.resolvingSymlinksInPath()
        if let existing = indexes[key] { return existing }
        let index = RepositoryIndex(url: key, runner: git)
        indexes[key] = index
        return index
    }

    func makePanel() -> SourceControlPanelState { SourceControlPanelState(data: self) }
}

/// Pure `@Observable` lightweight Source Control coordinator: status, stage / unstage, commit,
/// explicitly confirmed push, `gh pr status`, confirmed `gh pr create`, and a visibility-aware
/// `ChecksPanel` poller (`15s → 30s → 60s → 120s`, paused while hidden).
@MainActor
@Observable
final class SourceControlPanelState {
    private(set) var repoPath: String?
    private var index: RepositoryIndex?
    var status: GitRepositoryStatus? { index?.status }
    var isRefreshing: Bool { index?.isRefreshing ?? false }
    var isMutatingIndex: Bool { index?.isMutatingIndex ?? false }
    var isCommitting: Bool { index?.isCommitting ?? false }
    private(set) var isPushing = false
    private(set) var isCreatingPR = false
    var commitMessage = ""
    var lastError: String?
    var statusNotice: String?

    /// Push requires a two-step flow: `requestPush()` (shows alert) → `confirmPush()`.
    private(set) var pushConfirmationPending = false
    var prSheetPresented = false
    var prDraft = SourceControlPRDraft()
    private(set) var prConfirmationPending = false
    private(set) var lastCreatedPRURL: String?

    private(set) var ghAvailability: GitHubCLIAvailability = .unknown
    private(set) var prSummary: PRSummary?
    private(set) var checks: [PRCheckItem] = []
    private(set) var isRefreshingChecks = false
    private(set) var lastChecksRefreshAt: Date?
    private(set) var checksBackoff = ChecksPollingBackoff(isVisible: false)
    private(set) var isChecksPanelVisible = false
    private(set) var isSendingChecksPrompt = false

    @ObservationIgnored var captureActiveWriteTarget: (@MainActor () -> TerminalWriteTarget?)?
    @ObservationIgnored var sendToBoundTarget: (@MainActor (String, TerminalWriteTarget) async -> TerminalDeliveryResult)?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private let pollBox = ChecksPollTaskBox()

    let data: SourceControlStore

    init(data: SourceControlStore) {
        self.data = data
    }

    deinit { pollBox.cancel() }

    // MARK: - Derived

    private var repoURL: URL? { repoPath.map { URL(fileURLWithPath: $0, isDirectory: true) } }
    var trimmedCommitMessage: String { commitMessage.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canCommit: Bool { !trimmedCommitMessage.isEmpty && !(status?.staged.isEmpty ?? true) && !isCommitting }
    var failingChecks: [PRCheckItem] { checks.filter { $0.bucket == .fail } }
    var hasTerminalDeliveryWiring: Bool {
        captureActiveWriteTarget != nil && sendToBoundTarget != nil
    }
    var isPollingChecks: Bool { pollBox.isActive }
    var currentPollInterval: TimeInterval? { checksBackoff.currentInterval }

    // MARK: - Repository

    func configure(repoPath: String?) {
        guard repoPath != self.repoPath else { return }
        generation &+= 1
        pollBox.cancel()
        self.repoPath = repoPath
        index = repoURL.map(data.index(for:))
        commitMessage = ""
        lastError = nil
        statusNotice = nil
        pushConfirmationPending = false
        prConfirmationPending = false
        prSheetPresented = false
        prSummary = nil
        checks = []
        ghAvailability = .unknown
        lastChecksRefreshAt = nil
        isPushing = false; isCreatingPR = false; isRefreshingChecks = false
        checksBackoff.reset()
        if isChecksPanelVisible { startPollingIfNeeded() }
    }

    func refreshStatus(force: Bool = true) async {
        guard let index else { return }
        let gen = generation
        do {
            try await index.refresh(force: force)
            if gen == generation { lastError = nil }
        } catch {
            if gen == generation { lastError = SourceControlErrorFormatter.message(for: error) }
        }
    }

    func stage(_ change: GitFileChange) async { await mutateIndex(paths: [change.path], stage: true) }
    func unstage(_ change: GitFileChange) async { await mutateIndex(paths: [change.path], stage: false) }

    func stageAll() async {
        let paths = ((status?.unstaged ?? []) + (status?.untracked ?? [])).map(\.path)
        await mutateIndex(paths: Array(Set(paths)).sorted(), stage: true)
    }

    func unstageAll() async {
        await mutateIndex(paths: (status?.staged ?? []).map(\.path), stage: false)
    }

    private func mutateIndex(paths: [String], stage: Bool) async {
        guard let index else { return }
        let gen = generation
        do {
            try await index.mutate(paths: paths, stage: stage)
            if gen == generation { lastError = nil }
        } catch {
            await refreshAfterIndexFailure(error, index: index, generation: gen)
        }
    }

    private func refreshAfterIndexFailure(_ error: Error, index: RepositoryIndex, generation gen: UInt64) async {
        var message = SourceControlErrorFormatter.message(for: error)
        do {
            try await index.refresh(force: true)
        } catch {
            message += " " + SourceControlErrorFormatter.message(for: error)
        }
        if gen == generation { lastError = message }
    }

    @discardableResult
    func commit() async -> Bool {
        guard let index, !isCommitting else { return false }
        let message = trimmedCommitMessage
        guard !message.isEmpty else {
            lastError = "提交说明不能为空。"
            return false
        }
        guard !(status?.staged.isEmpty ?? true) else {
            lastError = "暂存区为空：请先暂存要提交的文件。"
            return false
        }
        let gen = generation
        do {
            let result = try await index.commit(message: message)
            switch result {
            case .committed(let sha):
                if gen == generation {
                    if trimmedCommitMessage == message { commitMessage = "" }
                    lastError = nil
                    statusNotice = sha.isEmpty ? "已提交。" : "已提交 \(sha)。"
                }
                do {
                    try await index.refresh(force: true)
                } catch {
                    if gen == generation { lastError = SourceControlErrorFormatter.message(for: error) }
                }
                return true
            case .indexChanged:
                if gen == generation { lastError = "暂存区已变化，请核对后重新提交。" }
                return false
            case .busy:
                return false
            }
        } catch {
            await refreshAfterIndexFailure(error, index: index, generation: gen)
            return false
        }
    }

    // MARK: - Confirmed Push

    func requestPush() {
        guard repoPath != nil, !isPushing else { return }
        pushConfirmationPending = true
    }

    func cancelPush() { pushConfirmationPending = false }

    /// Executes `git push` ONLY after `requestPush()` armed the confirmation (never silent).
    @discardableResult
    func confirmPush() async -> Bool {
        guard pushConfirmationPending, let repoURL, !isPushing else { return false }
        pushConfirmationPending = false
        let gen = generation
        let needsUpstream = status?.upstream == nil && !(status?.isDetachedHead ?? true)
        let branch = needsUpstream ? status?.branch : nil
        isPushing = true
        defer { if gen == generation { isPushing = false } }
        do {
            let output = try await data.git.push(in: repoURL, remote: "origin", branch: branch, setUpstream: needsUpstream, confirmed: true)
            guard gen == generation else { return false }
            lastError = nil
            statusNotice = output.isEmpty ? "推送完成。" : String(output.suffix(240))
        } catch {
            guard gen == generation else { return false }
            lastError = SourceControlErrorFormatter.message(for: error)
            return false
        }
        isPushing = false
        await refreshStatus()
        return true
    }

    // MARK: - Confirmed PR Create

    func presentPRSheet() {
        if prDraft.trimmedTitle.isEmpty, let branch = status?.branch, !branch.isEmpty {
            prDraft.title = branch
        }
        prConfirmationPending = false
        prSheetPresented = true
    }

    /// Validates the draft and arms the explicit confirmation step.
    @discardableResult
    func requestCreatePR() -> Bool {
        guard repoPath != nil, !isCreatingPR else { return false }
        guard !prDraft.trimmedTitle.isEmpty else {
            lastError = "PR 标题不能为空。"
            return false
        }
        prConfirmationPending = true
        return true
    }

    func cancelCreatePR() { prConfirmationPending = false }

    @discardableResult
    func confirmCreatePR() async -> Bool {
        guard prConfirmationPending, let repoURL, !isCreatingPR else { return false }
        prConfirmationPending = false
        let draft = prDraft
        let gen = generation
        isCreatingPR = true
        defer { if gen == generation { isCreatingPR = false } }
        do {
            let url = try await data.github.createPR(
                in: repoURL, title: draft.trimmedTitle, body: draft.body,
                base: draft.trimmedBase, draft: draft.isDraft, confirmed: true
            )
            guard gen == generation else { return false }
            lastCreatedPRURL = url
            statusNotice = url.isEmpty ? "已创建 Pull Request。" : "已创建 PR：\(url)"
            lastError = nil
            prSheetPresented = false
            prDraft = SourceControlPRDraft()
            ghAvailability = .ready
        } catch {
            guard gen == generation else { return false }
            applyGitHubError(error)
            return false
        }
        isCreatingPR = false
        await refreshChecksNow()
        return true
    }

    // MARK: - Checks Polling (visibility-aware)

    func setChecksPanelVisible(_ visible: Bool) {
        guard visible != isChecksPanelVisible else { return }
        isChecksPanelVisible = visible
        checksBackoff.setVisible(visible)
        if visible { startPollingIfNeeded() } else { pollBox.cancel() }
    }

    func stopPolling() { pollBox.cancel() }

    private func startPollingIfNeeded() {
        guard isChecksPanelVisible, repoPath != nil, !pollBox.isActive else { return }
        let token = pollBox.nextToken()
        let sleeper = data.sleeper
        let task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                // Strong reference only lives for the duration of one poll, never across the sleep.
                guard let interval = await self?.pollOnce(), !Task.isCancelled else { break }
                do { try await sleeper(interval) } catch { break }
            }
            self?.pollBox.clear(token: token)
        }
        pollBox.install(task, token: token)
    }

    private func pollOnce() async -> TimeInterval? {
        await refreshChecks()
        return checksBackoff.currentInterval
    }

    /// Manual `[刷新]`: resets backoff to the fastest cadence and polls immediately.
    func refreshChecksNow() async {
        checksBackoff.reset()
        await refreshChecks()
    }

    func refreshChecks() async {
        guard let repoURL, !isRefreshingChecks else { return }
        let gen = generation
        isRefreshingChecks = true
        defer { if gen == generation { isRefreshingChecks = false } }
        do {
            let pr = try await data.github.prStatus(in: repoURL)
            guard gen == generation else { return }
            prSummary = pr
            let items = try await data.github.prChecks(in: repoURL, prNumber: pr.number)
            guard gen == generation else { return }
            checks = items
            ghAvailability = .ready
            lastChecksRefreshAt = Date()
            checksBackoff.recordPoll(checks: items)
        } catch {
            guard gen == generation else { return }
            applyGitHubError(error)
            checksBackoff.recordPoll(checks: checks)
        }
    }

    private func applyGitHubError(_ error: Error) {
        switch error as? GitHubCLIError {
        case .cliNotInstalled?: ghAvailability = .notInstalled
        case .notAuthenticated(let msg)?: ghAvailability = .notAuthenticated(msg)
        case .noPullRequestFound?:
            ghAvailability = .noPullRequest
            prSummary = nil
            checks = []
        default: lastError = SourceControlErrorFormatter.message(for: error)
        }
    }

    /// 1-click `[发回终端修复]`: formats failing checks (ANSI / bracketed-paste safe) and delivers
    /// strictly to the caller-captured `boundTarget`.
    @discardableResult
    func sendFailingChecksToTerminal(boundTarget: TerminalWriteTarget) async -> Bool {
        guard !isSendingChecksPrompt else { return false }
        let prompt = GitHubCLIRunner.formatFailedChecksPrompt(checks, prNumber: prSummary?.number)
        guard !prompt.isEmpty else { return false }
        guard let sendToBoundTarget else {
            lastError = "没有可投递的终端。"
            return false
        }
        isSendingChecksPrompt = true
        defer { isSendingChecksPrompt = false }
        lastError = nil
        let outcome = await sendToBoundTarget(prompt, boundTarget)
        switch outcome {
        case .written:
            statusNotice = "已将 \(failingChecks.count) 项失败检查发回终端。"
            return true
        case .rejected(.bracketedPasteRequired):
            lastError = "目标终端未开启括号粘贴模式，已阻止多行发送。"
            return false
        case .rejected(.wrongSession), .rejected(.staleGeneration), .rejected(.notAttached), .rejected(.closed):
            lastError = "会话已变化，未执行。"
            return false
        default:
            lastError = "终端未就绪，未能发送失败检查。"
            return false
        }
    }
}

/// Lock-protected poll task slot so `deinit` (nonisolated) can cancel the loop safely.
private final class ChecksPollTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var token: UInt64 = 0
    private var task: Task<Void, Never>?

    var isActive: Bool { lock.withLock { task != nil } }

    func nextToken() -> UInt64 { lock.withLock { token &+= 1; return token } }

    func install(_ next: Task<Void, Never>, token expected: UInt64) {
        let stale: Task<Void, Never>? = lock.withLock {
            guard token == expected else { return next }
            let old = task
            task = next
            return old
        }
        stale?.cancel()
    }

    func clear(token expected: UInt64) { lock.withLock { if token == expected { task = nil } } }

    func cancel() {
        let old: Task<Void, Never>? = lock.withLock { token &+= 1; let t = task; task = nil; return t }
        old?.cancel()
    }
}
