import Foundation
import Observation

/// Pure `@Observable` store coordinating Worktree create / sleep / wake / guarded-close
/// actions and SHA-256 `airtty.yaml` repository trust state.
@MainActor
@Observable
final class WorktreeWorkbenchStore {
    var entries: [WorktreeEntry]
    var isBusy = false
    var lastError: String?
    var trustedConfigHashes: [String: String]

    @ObservationIgnored var onCreateWorktree: (@MainActor (_ request: WorktreeCreateRequest) async throws -> WorktreeEntry?)?
    @ObservationIgnored var onSleepWorktree: (@MainActor (_ entry: WorktreeEntry) async throws -> Void)?
    @ObservationIgnored var onWakeWorktree: (@MainActor (_ entry: WorktreeEntry) async throws -> Void)?
    @ObservationIgnored var onCloseWorktree: (@MainActor (_ entry: WorktreeEntry, _ force: Bool) async throws -> Void)?
    @ObservationIgnored var onTrustConfig: (@MainActor (_ draft: AirttyConfigTrustDraft) -> Void)?
    @ObservationIgnored var onOpenReadOnlyConfig: (@MainActor (_ draft: AirttyConfigTrustDraft) -> Void)?

    init(
        entries: [WorktreeEntry] = [],
        trustedConfigHashes: [String: String] = [:]
    ) {
        self.entries = entries
        self.trustedConfigHashes = trustedConfigHashes
    }

    var activeEntries: [WorktreeEntry] {
        entries.filter { !$0.isSleeping }
    }

    var sleepingEntries: [WorktreeEntry] {
        entries.filter(\.isSleeping)
    }

    @discardableResult
    func createWorktree(_ request: WorktreeCreateRequest) async -> Bool {
        guard !isBusy else { return false }
        switch WorktreeBranchValidator.validate(request.branch) {
        case .success:
            break
        case let .failure(error):
            lastError = error.localizedDescription
            return false
        }
        let validatedBaseRef: String
        switch WorktreeBranchValidator.validateBaseRef(request.baseRef) {
        case let .success(ref):
            validatedBaseRef = ref
        case let .failure(error):
            lastError = error.localizedDescription
            return false
        }

        lastError = nil
        isBusy = true
        defer { isBusy = false }

        var sanitized = request
        sanitized.baseRef = validatedBaseRef
        if !sanitized.isThisMac {
            sanitized.enableAPFSClone = false
            sanitized.apfsCloneDirs = []
        }

        do {
            if let onCreateWorktree {
                if let created = try await onCreateWorktree(sanitized) {
                    entries.insert(created, at: 0)
                }
            } else {
                let slug = sanitized.branch.replacingOccurrences(of: "/", with: "-")
                let entry = WorktreeEntry(
                    branch: sanitized.branch,
                    path: sanitized.isThisMac ? "~/worktrees/\(slug)" : "/srv/worktrees/\(slug)",
                    nodeLabel: sanitized.nodeLabel,
                    nodeTier: sanitized.nodeTier,
                    isThisMac: sanitized.isThisMac,
                    state: .active,
                    agentKind: sanitized.agentKind,
                    apfsClonedDirs: sanitized.enableAPFSClone ? sanitized.apfsCloneDirs : []
                )
                entries.insert(entry, at: 0)
            }
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    func sleepWorktree(_ entry: WorktreeEntry, summary: String? = nil) async {
        lastError = nil
        do {
            try await onSleepWorktree?(entry)
            if let idx = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[idx].state = .sleeping
                if let summary, !summary.isEmpty {
                    entries[idx].resumeSummary = summary
                }
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func wakeWorktree(_ entry: WorktreeEntry) async {
        lastError = nil
        do {
            try await onWakeWorktree?(entry)
            if let idx = entries.firstIndex(where: { $0.id == entry.id }) {
                entries[idx].state = entries[idx].isDirty ? .dirty : .active
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Saves SHA-256 trust hash for `draft` unless `preset: yolo` or hash is empty.
    @discardableResult
    func trustAndSave(_ draft: AirttyConfigTrustDraft) -> Bool {
        guard draft.canTrustAndSave else {
            lastError = draft.isPresetYolo
                ? "已拒绝信任：airtty.yaml 严禁使用 preset: yolo。"
                : "无法信任：缺少有效的 SHA-256 指纹。"
            return false
        }
        lastError = nil
        var accepted = draft
        accepted.isTrusted = true
        trustedConfigHashes[accepted.repoPath] = accepted.configSHA256
        onTrustConfig?(accepted)
        return true
    }

    func openReadOnly(_ draft: AirttyConfigTrustDraft) {
        lastError = nil
        onOpenReadOnlyConfig?(draft)
    }

    func requiresTrustPrompt(for draft: AirttyConfigTrustDraft) -> Bool {
        if draft.isPresetYolo { return true }
        let cleanSHA = draft.configSHA256.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSHA.isEmpty,
              let stored = trustedConfigHashes[draft.repoPath]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !stored.isEmpty else {
            return true
        }
        return stored.lowercased() != cleanSHA.lowercased()
    }

    fileprivate func performClose(_ entry: WorktreeEntry, force: Bool) async -> Bool {
        isBusy = true
        defer { isBusy = false }
        do {
            try await onCloseWorktree?(entry, force)
            entries.removeAll { $0.id == entry.id }
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }
}

@MainActor
@Observable
final class WorktreePanelState {
    let data: WorktreeWorkbenchStore
    private(set) var pendingDeleteEntry: WorktreeEntry?
    var forceConfirmDelete = false
    var lastError: String?

    init(data: WorktreeWorkbenchStore) {
        self.data = data
    }

    /// Requests deletion of `entry`. Refuses silent delete when `isDirty || state == .dirty || unpushedCount > 0`
    /// or when `gateRemovalOnArchiveHook` failed, staging `pendingDeleteEntry` for explicit confirmation.
    @discardableResult
    func requestClose(_ entry: WorktreeEntry) async -> WorktreeDeleteGuardResult {
        guard !data.isBusy else {
            return .requiresForceConfirmation(reasons: ["当前有正在执行的 Worktree 操作，请稍候。"])
        }
        lastError = nil
        guard let latest = data.entries.first(where: { $0.id == entry.id }) else { return .allowed }
        let guardResult = WorktreeDeleteGuard.evaluate(entry: latest, forceConfirmed: false)
        switch guardResult {
        case .allowed:
            pendingDeleteEntry = nil
            forceConfirmDelete = false
            _ = await data.performClose(latest, force: false)
            return .allowed
        case .requiresForceConfirmation:
            pendingDeleteEntry = latest
            forceConfirmDelete = false
            return guardResult
        }
    }

    /// Confirms deletion of `pendingDeleteEntry` using its freshest entry state.
    /// Rejects unless `forceConfirmDelete == true` whenever the worktree triggers hard protection.
    @discardableResult
    func confirmPendingClose() async -> Bool {
        guard !data.isBusy, let staged = pendingDeleteEntry else { return false }
        guard let current = data.entries.first(where: { $0.id == staged.id }) else {
            pendingDeleteEntry = nil
            forceConfirmDelete = false
            return false
        }
        pendingDeleteEntry = current
        let guardResult = WorktreeDeleteGuard.evaluate(entry: current, forceConfirmed: forceConfirmDelete)
        switch guardResult {
        case .allowed:
            let deleted = await data.performClose(current, force: current.requiresDeleteConfirmation)
            if deleted {
                pendingDeleteEntry = nil
                forceConfirmDelete = false
            }
            return deleted
        case let .requiresForceConfirmation(reasons):
            lastError = reasons.first ?? "请先勾选强制删除确认框。"
            return false
        }
    }

    func cancelPendingClose() {
        pendingDeleteEntry = nil
        forceConfirmDelete = false
        lastError = nil
    }
}
