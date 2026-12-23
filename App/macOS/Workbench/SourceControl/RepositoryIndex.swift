import Foundation
import Observation
import SSHMonCore
import SSHMonSSHMac

/// All index reads and mutations for a repository pass through this owner.
@MainActor
@Observable
final class RepositoryIndex {
    private let url: URL
    private let runner: any GitSourceControlRunning
    private(set) var status: GitRepositoryStatus?
    private(set) var isRefreshing = false
    private(set) var isMutatingIndex = false
    private(set) var isCommitting = false
    @ObservationIgnored private var revision: UInt64 = 0

    init(url: URL, runner: any GitSourceControlRunning) {
        self.url = url
        self.runner = runner
    }

    func refresh(force: Bool) async throws {
        guard !isMutatingIndex, !isCommitting else { return }
        revision &+= 1
        let snapshot = revision
        isRefreshing = true
        defer { if revision == snapshot { isRefreshing = false } }
        do {
            let fresh = try await runner.status(in: url, forceRefresh: force)
            if revision == snapshot { status = fresh }
        } catch {
            guard revision == snapshot else { return }
            status = nil
            throw error
        }
    }

    private func invalidate() {
        revision &+= 1
        isRefreshing = false
        status = nil
    }

    func mutate(paths: [String], stage: Bool) async throws {
        guard !isMutatingIndex, !isCommitting, !paths.isEmpty else { return }
        isMutatingIndex = true
        defer { isMutatingIndex = false }
        invalidate()
        if stage {
            try await runner.stage(paths: paths, in: url)
        } else {
            try await runner.unstage(paths: paths, in: url)
        }
        status = try await runner.status(in: url, forceRefresh: true)
    }

    enum CommitResult {
        case committed(String)
        case indexChanged
        case busy
    }

    func commit(message: String) async throws -> CommitResult {
        guard !isCommitting, !isMutatingIndex else { return .busy }
        guard let expected = status, !expected.staged.isEmpty else { return .indexChanged }
        isCommitting = true
        defer { isCommitting = false }
        invalidate()
        let fresh = try await runner.status(in: url, forceRefresh: true)
        guard fresh.branch == expected.branch, fresh.staged == expected.staged else {
            status = fresh
            return .indexChanged
        }
        let sha = try await runner.commit(message: message, in: url)
        return .committed(sha)
    }
}
