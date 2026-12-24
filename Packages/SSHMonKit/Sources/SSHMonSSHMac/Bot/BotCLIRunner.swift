#if os(macOS)
import Foundation
import SSHMonCore

/// Hybrid non-blocking runner for Bot CLI conversation turns (`claude`, `codex`, `gemini`, `agy`, `opencode`).
/// - Executes local turns directly via `Foundation.Process` (zero shell interpolation, non-blocking `Pipe` readability handlers).
/// - Always prepends `dirname(binaryPath)` to `PATH` so `#!/usr/bin/env node` shims succeed under stripped GUI `PATH`.
/// - Bridges remote SSH buffered or line-streaming closures into the exact same `AsyncStream<BotCLIStreamEvent>`.
/// - Enforces bounded `256 KiB` line buffers, credential redaction, and clean `SIGINT` -> `1.2s` -> `SIGTERM` -> `SIGKILL` cancellation.
public actor BotCLIRunner {
    public static let defaultCancelGraceSeconds: TimeInterval = 1.2
    private static let postTermKillDelaySeconds: TimeInterval = 1.5
    private static let postExitPipeDrainSeconds: TimeInterval = 1.0
    private static let maxStderrTailBytes = 16 * 1024

    public typealias RemoteBufferedExecutor = @Sendable (
        _ shellCommand: String
    ) async throws -> (stdout: String, stderr: String, exitCode: Int32)

    public typealias RemoteLineStreamExecutor = @Sendable (
        _ shellCommand: String,
        _ onStdoutLine: @escaping @Sendable (String) -> Void,
        _ onStderrLine: @escaping @Sendable (String) -> Void
    ) async throws -> Int32

    private struct ActiveEntry {
        let token: UUID
        let kind: ActiveKind
    }

    private enum ActiveKind {
        case local(BotLocalProcessRun)
        case remote(Task<Void, Never>)
    }

    public let cancelGraceSeconds: TimeInterval
    private var activeRuns: [UUID: ActiveEntry] = [:]

    public init(cancelGraceSeconds: TimeInterval = BotCLIRunner.defaultCancelGraceSeconds) {
        self.cancelGraceSeconds = max(0.05, cancelGraceSeconds)
    }

    public var activeRunCount: Int { activeRuns.count }

    public func isRunning(_ runID: UUID) -> Bool {
        activeRuns[runID] != nil
    }

    /// Always places `dirname(binaryPath)` first, then `enrichedPATH`, then `basePATH`, deduplicated in order.
    public static func buildEnrichedPATH(
        binaryPath: String,
        enrichedPATH: String? = nil,
        basePATH: String? = ProcessInfo.processInfo.environment["PATH"]
    ) -> String {
        var result: [String] = []
        var seen = Set<String>()
        func add(_ segment: String) {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            result.append(trimmed)
        }
        let cleanBinary = binaryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanBinary.contains("/") {
            let binDir = URL(fileURLWithPath: cleanBinary).deletingLastPathComponent().path
            if !binDir.isEmpty { add(binDir) }
        }
        for raw in [enrichedPATH, basePATH].compactMap({ $0 }) {
            for part in raw.split(separator: ":", omittingEmptySubsequences: true) {
                add(String(part))
            }
        }
        return result.joined(separator: ":")
    }

    /// Expands `""`, `"~"`, and `"~/..."` safely against `homeDirectory`.
    public static func expandWorkingDirectory(
        _ raw: String,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "~" { return homeDirectory }
        if trimmed.hasPrefix("~/") {
            return homeDirectory.appendingPathComponent(String(trimmed.dropFirst(2)), isDirectory: true)
        }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
    }

    /// Runs one local structured CLI turn without spawning a shell.
    public func runLocalTurn(
        runID: UUID = UUID(),
        binaryPath: String,
        invocation: BotCLIInvocation,
        workingDirectory: String = "~",
        enrichedPATH: String? = nil,
        extraEnvironment: [String: String] = [:]
    ) -> AsyncStream<BotCLIStreamEvent> {
        if let existing = activeRuns.removeValue(forKey: runID) {
            triggerCancelFireAndForget(existing.kind, graceSeconds: cancelGraceSeconds)
        }

        let (stream, continuation) = AsyncStream<BotCLIStreamEvent>.makeStream()
        let cleanBinary = binaryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let fm = FileManager.default
        guard !cleanBinary.isEmpty, fm.isExecutableFile(atPath: cleanBinary) else {
            continuation.yield(.failed(
                message: BotSecretRedactor.redact("CLI executable not found or not executable: \(cleanBinary)"),
                exitCode: nil
            ))
            continuation.finish()
            return stream
        }

        let cwdURL = Self.expandWorkingDirectory(workingDirectory)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: cwdURL.path, isDirectory: &isDir), isDir.boolValue else {
            continuation.yield(.failed(
                message: BotSecretRedactor.redact("Working directory does not exist: \(cwdURL.path)"),
                exitCode: nil
            ))
            continuation.finish()
            return stream
        }

        var env = ProcessInfo.processInfo.environment
        for (k, v) in invocation.environmentOverrides where k != "PATH" { env[k] = v }
        for (k, v) in extraEnvironment where k != "PATH" { env[k] = v }
        let combinedExtraPATH = [enrichedPATH, extraEnvironment["PATH"], invocation.environmentOverrides["PATH"]]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ":")
        env["PATH"] = Self.buildEnrichedPATH(
            binaryPath: cleanBinary,
            enrichedPATH: combinedExtraPATH.isEmpty ? nil : combinedExtraPATH,
            basePATH: env["PATH"]
        )

        let token = UUID()
        let grace = cancelGraceSeconds
        let run = BotLocalProcessRun(
            engine: invocation.engine,
            continuation: continuation,
            maxStderrTailBytes: Self.maxStderrTailBytes,
            postExitDrainSeconds: Self.postExitPipeDrainSeconds,
            postTermKillDelaySeconds: Self.postTermKillDelaySeconds,
            onFinished: { [weak self] in
                Task {
                    await self?.removeRun(id: runID, token: token)
                    continuation.finish()
                }
            }
        )
        continuation.onTermination = { @Sendable reason in
            if case .cancelled = reason {
                run.requestCancel(graceSeconds: grace)
            }
        }

        activeRuns[runID] = ActiveEntry(token: token, kind: .local(run))
        if let launchError = run.launch(
            binaryPath: cleanBinary,
            arguments: invocation.arguments,
            currentDirectoryURL: cwdURL,
            environment: env,
            defaultCancelGraceSeconds: grace
        ) {
            removeRun(id: runID, token: token)
            continuation.yield(.failed(message: BotSecretRedactor.redact(launchError), exitCode: nil))
            continuation.finish()
        }
        return stream
    }

    /// Bridges a buffered remote SSH execution closure into the canonical `AsyncStream<BotCLIStreamEvent>`.
    public func runRemoteTurn(
        runID: UUID = UUID(),
        invocation: BotCLIInvocation,
        workingDirectory: String = "~",
        resolvedBinary: String? = nil,
        enrichedPATHPrefix: String? = nil,
        execute: @escaping RemoteBufferedExecutor
    ) -> AsyncStream<BotCLIStreamEvent> {
        if let existing = activeRuns.removeValue(forKey: runID) {
            triggerCancelFireAndForget(existing.kind, graceSeconds: cancelGraceSeconds)
        }
        let shellCommand = BotCLIInvocationBuilder.buildRemoteShellCommand(
            invocation: invocation,
            workingDirectory: workingDirectory,
            resolvedBinary: resolvedBinary,
            enrichedPATHPrefix: enrichedPATHPrefix
        )
        let (stream, continuation) = AsyncStream<BotCLIStreamEvent>.makeStream()
        let token = UUID()
        let task = Task { [weak self] in
            var parser = BotCLIStreamParser(engine: invocation.engine)
            do {
                let result = try await execute(shellCommand)
                if Task.isCancelled {
                    continuation.yield(.failed(message: "已取消执行", exitCode: nil))
                } else {
                    for line in result.stdout.split(separator: "\n", omittingEmptySubsequences: false) {
                        for event in parser.parseLine(String(line), isStderr: false) {
                            continuation.yield(event.redacted())
                        }
                    }
                    for line in result.stderr.split(separator: "\n", omittingEmptySubsequences: false) {
                        for event in parser.parseLine(String(line), isStderr: true) {
                            continuation.yield(event.redacted())
                        }
                    }
                    let stderrTail = BotSecretRedactor.redactExcerpt(result.stderr, maxCharacters: 4_000)
                    for event in parser.finish(exitCode: result.exitCode, stderrTail: stderrTail) {
                        continuation.yield(event.redacted())
                    }
                }
            } catch is CancellationError {
                if !parser.didEmitTerminalEvent {
                    continuation.yield(.failed(message: "已取消执行", exitCode: nil))
                }
            } catch {
                let message = BotSecretRedactor.redact(error.localizedDescription)
                for event in parser.parseLine(message, isStderr: true) {
                    continuation.yield(event.redacted())
                }
                if !parser.didEmitTerminalEvent {
                    continuation.yield(.failed(message: message, exitCode: nil))
                }
            }
            await self?.removeRun(id: runID, token: token)
            continuation.finish()
        }
        continuation.onTermination = { @Sendable reason in
            if case .cancelled = reason { task.cancel() }
        }
        activeRuns[runID] = ActiveEntry(token: token, kind: .remote(task))
        return stream
    }

    /// Bridges an incremental line-streaming remote SSH closure into `AsyncStream<BotCLIStreamEvent>`.
    public func runRemoteStreamingTurn(
        runID: UUID = UUID(),
        invocation: BotCLIInvocation,
        workingDirectory: String = "~",
        resolvedBinary: String? = nil,
        enrichedPATHPrefix: String? = nil,
        execute: @escaping RemoteLineStreamExecutor
    ) -> AsyncStream<BotCLIStreamEvent> {
        if let existing = activeRuns.removeValue(forKey: runID) {
            triggerCancelFireAndForget(existing.kind, graceSeconds: cancelGraceSeconds)
        }
        let shellCommand = BotCLIInvocationBuilder.buildRemoteShellCommand(
            invocation: invocation,
            workingDirectory: workingDirectory,
            resolvedBinary: resolvedBinary,
            enrichedPATHPrefix: enrichedPATHPrefix
        )
        let (stream, continuation) = AsyncStream<BotCLIStreamEvent>.makeStream()
        let sink = BotSynchronizedRemoteParser(
            engine: invocation.engine,
            continuation: continuation,
            maxStderrTailBytes: Self.maxStderrTailBytes
        )
        let token = UUID()
        let task = Task { [weak self] in
            do {
                let exitCode = try await execute(
                    shellCommand,
                    { line in sink.consume(line: line, isStderr: false) },
                    { line in sink.consume(line: line, isStderr: true) }
                )
                if Task.isCancelled {
                    sink.finishCancelled()
                } else {
                    sink.finish(exitCode: exitCode)
                }
            } catch is CancellationError {
                sink.finishCancelled()
            } catch {
                sink.finish(errorMessage: error.localizedDescription)
            }
            await self?.removeRun(id: runID, token: token)
            continuation.finish()
        }
        continuation.onTermination = { @Sendable reason in
            if case .cancelled = reason { task.cancel() }
        }
        activeRuns[runID] = ActiveEntry(token: token, kind: .remote(task))
        return stream
    }

    /// Cancels an active turn cleanly: sends `SIGINT`, waits `cancelGraceSeconds` (default `1.2s`),
    /// escalates to `SIGTERM` (and `SIGKILL` safety net), and waits until the subprocess is reaped.
    public func cancel(runID: UUID) async {
        guard let entry = activeRuns.removeValue(forKey: runID) else { return }
        switch entry.kind {
        case .local(let localRun):
            localRun.requestCancel(graceSeconds: cancelGraceSeconds)
            await localRun.waitForExit()
        case .remote(let task):
            task.cancel()
            _ = await task.value
        }
    }

    /// Cancels and reaps all currently active runs.
    public func cancelAll() async {
        for id in Array(activeRuns.keys) {
            await cancel(runID: id)
        }
    }

    private func removeRun(id: UUID, token: UUID) {
        if activeRuns[id]?.token == token {
            activeRuns.removeValue(forKey: id)
        }
    }

    private func triggerCancelFireAndForget(_ kind: ActiveKind, graceSeconds: TimeInterval) {
        switch kind {
        case .local(let localRun): localRun.requestCancel(graceSeconds: graceSeconds)
        case .remote(let task): task.cancel()
        }
    }
}
#endif
