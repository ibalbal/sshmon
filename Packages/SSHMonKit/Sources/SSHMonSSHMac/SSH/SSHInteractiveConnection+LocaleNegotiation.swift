#if os(macOS)
import Darwin
import Foundation
import SSHMonCore

extension SSHInteractiveConnection {
    struct RemoteLocaleNegotiation: Equatable, Sendable {
        let locale: String
        let requiresBootstrap: Bool
    }

    private enum CachedLocaleResult: Equatable, Sendable {
        case keep
        case negotiated(RemoteLocaleNegotiation)
    }

    private final class RemoteLocaleCache: @unchecked Sendable {
        static let shared = RemoteLocaleCache()
        static let ttl: TimeInterval = 30 * 60

        private struct Entry {
            let result: CachedLocaleResult
            let expiresAt: Date
        }

        private let lock = NSLock()
        private var entries: [String: Entry] = [:]

        func get(_ key: String, now: Date = Date()) -> CachedLocaleResult? {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[key] else { return nil }
            if now >= entry.expiresAt {
                entries.removeValue(forKey: key)
                return nil
            }
            return entry.result
        }

        func set(_ key: String, result: CachedLocaleResult, now: Date = Date()) {
            lock.lock()
            if entries.count > 128 {
                entries = entries.filter { $0.value.expiresAt > now }
            }
            entries[key] = Entry(result: result, expiresAt: now.addingTimeInterval(Self.ttl))
            lock.unlock()
        }

        func clear() {
            lock.lock()
            entries.removeAll()
            lock.unlock()
        }
    }

    static func remoteLocaleCacheKey(for config: SSHConnectionConfiguration) -> String {
        let portPart = config.port.map(String.init) ?? ""
        let userPart = config.username ?? ""
        let jumpPart = config.jumpChannelID?.uuidString ?? ""
        let peerPart = config.peerNodeID ?? ""
        return "\(config.host)|\(portPart)|\(userPart)|\(config.usesSSHConfig ? 1 : 0)|\(jumpPart)|\(peerPart)"
    }

    static func clearRemoteLocaleCacheForTesting() {
        RemoteLocaleCache.shared.clear()
    }

    static func seedRemoteLocaleCacheForTesting(for config: SSHConnectionConfiguration, locale: String?, requiresBootstrap: Bool = false) {
        let key = remoteLocaleCacheKey(for: config)
        if let locale {
            RemoteLocaleCache.shared.set(key, result: .negotiated(RemoteLocaleNegotiation(locale: locale, requiresBootstrap: requiresBootstrap)))
        } else {
            RemoteLocaleCache.shared.set(key, result: .keep)
        }
    }

    static func cachedRemoteLocaleForTesting(for config: SSHConnectionConfiguration) -> (hit: Bool, locale: String?, requiresBootstrap: Bool) {
        let key = remoteLocaleCacheKey(for: config)
        guard let cached = RemoteLocaleCache.shared.get(key) else {
            return (false, nil, false)
        }
        switch cached {
        case .keep:
            return (true, nil, false)
        case .negotiated(let neg):
            return (true, neg.locale, neg.requiresBootstrap)
        }
    }

    static func waitForProcessExit(
        _ proc: Process,
        timeout: TimeInterval,
        exitSemaphore: DispatchSemaphore,
        cancellationCheck: (() throws -> Void)? = nil
    ) throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let cancellationCheck {
                do {
                    try cancellationCheck()
                } catch {
                    proc.terminate()
                    throw error
                }
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                break
            }
            let slice = cancellationCheck != nil ? min(remaining, 0.04) : remaining
            if exitSemaphore.wait(timeout: .now() + slice) == .success {
                return true
            }
        }
        if !proc.isRunning {
            return true
        }
        proc.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) {
            if proc.isRunning { _ = Darwin.kill(proc.processIdentifier, SIGKILL) }
        }
        return false
    }

    func runQuickMuxCommand(_ arguments: [String], environment: [String: String], timeout: TimeInterval = 0.4, maxBytes: Int = 256) -> String? {
        if (try? checkCancellation()) == nil { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = arguments
        let outPipe = Pipe()
        let outRead = outPipe.fileHandleForReading
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        proc.environment = environment
        let exitSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exitSem.signal() }
        do {
            try proc.run()
        } catch {
            proc.terminationHandler = nil
            try? outPipe.fileHandleForWriting.close()
            try? outRead.close()
            return nil
        }
        try? outPipe.fileHandleForWriting.close()
        final class CollectedBuffer: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            func append(_ chunk: Data, limit: Int) {
                lock.lock()
                if data.count < limit {
                    data.append(chunk.prefix(limit - data.count))
                }
                lock.unlock()
            }
            func string() -> String {
                lock.lock()
                defer { lock.unlock() }
                return String(decoding: data, as: UTF8.self)
            }
        }
        let collected = CollectedBuffer()
        let outGroup = DispatchGroup()
        outGroup.enter()
        let chunkLimit = max(256, maxBytes)
        DispatchQueue.global(qos: .utility).async {
            defer { try? outRead.close(); outGroup.leave() }
            while let chunk = SSHStreamPipe.readChunk(from: outRead, maxBytes: min(4_096, chunkLimit)) {
                collected.append(chunk, limit: chunkLimit)
            }
        }
        let exited = (try? Self.waitForProcessExit(proc, timeout: timeout, exitSemaphore: exitSem) {
            try self.checkCancellation()
        }) ?? false
        guard exited else { return nil }
        _ = outGroup.wait(timeout: .now() + 0.1)
        guard proc.terminationStatus == 0 else { return nil }
        return collected.string().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func hasCustomRemoteCommand() -> Bool {
        guard configuration.usesSSHConfig, configuration.jumpChannelID == nil, configuration.peerNodeID == nil else {
            return false
        }
        let proc = Process()
        let out = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = ["-G"] + SSHArguments.interactiveSession(configuration, controlPath: controlPath)
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        proc.environment = ["PATH": "/usr/bin:/bin", "SSH_ASKPASS_REQUIRE": "never"]
        let exitSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exitSem.signal() }
        do {
            try proc.run()
        } catch {
            proc.terminationHandler = nil
            try? out.fileHandleForWriting.close()
            try? out.fileHandleForReading.close()
            return false
        }
        // Close the parent's copy of the write end so EOF arrives as soon as `ssh -G` exits.
        try? out.fileHandleForWriting.close()
        final class ProbeBuffer: @unchecked Sendable {
            private let lock = NSLock()
            private var storage = Data()
            func append(_ chunk: Data, limit: Int) {
                lock.lock()
                if storage.count < limit { storage.append(chunk.prefix(limit - storage.count)) }
                lock.unlock()
            }
            var data: Data {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
        }
        let collected = ProbeBuffer()
        let readGroup = DispatchGroup()
        readGroup.enter()
        let reader = out.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            defer { try? reader.close(); readGroup.leave() }
            while let chunk = SSHStreamPipe.readChunk(from: reader, maxBytes: 4_096) {
                collected.append(chunk, limit: 256 * 1_024)
            }
        }
        // Slow `Match exec` rules in ~/.ssh/config must never stall the connect path.
        let exited = (try? Self.waitForProcessExit(proc, timeout: 2, exitSemaphore: exitSem) {
            try self.checkCancellation()
        }) ?? false
        guard exited else { return false }
        _ = readGroup.wait(timeout: .now() + 0.2)
        guard proc.terminationStatus == 0 else { return false }
        let text = String(decoding: collected.data, as: UTF8.self)
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.hasPrefix("remotecommand ") {
                return trimmed != "remotecommand none"
            }
        }
        return false
    }

    /// Probes the authenticated mux master to ensure the remote shell has an active,
    /// installed UTF-8 locale even when `/etc/default/locale` is unset or `sshd_config`
    /// disables `AcceptEnv LANG`. Results are cached per host for 30 minutes to eliminate
    /// repeated serial probe subprocesses on new tabs and reconnects.
    func probeRemoteUTF8Locale() -> RemoteLocaleNegotiation? {
        let cacheKey = Self.remoteLocaleCacheKey(for: configuration)
        if let cached = RemoteLocaleCache.shared.get(cacheKey) {
            switch cached {
            case .keep:
                return nil
            case .negotiated(let neg):
                return neg
            }
        }

        let probeScript = "sh -c 'case \"$(locale charmap 2>/dev/null)\" in UTF-8|utf8|utf-8) printf KEEP; exit 0;; esac; for loc in en_US.UTF-8 C.UTF-8 C.utf8 en_US.utf8 zh_CN.UTF-8 zh_CN.utf8 UTF-8; do case \"$(LANG=\"$loc\" LC_ALL=\"$loc\" locale charmap 2>/dev/null)\" in UTF-8|utf8|utf-8) printf \"%s\" \"$loc\"; exit 0;; esac; done; for loc in $(locale -a 2>/dev/null); do case \"$loc\" in *[Uu][Tt][Ff]-8|*[Uu][Tt][Ff]8) case \"$(LANG=\"$loc\" LC_ALL=\"$loc\" locale charmap 2>/dev/null)\" in UTF-8|utf8|utf-8) printf \"%s\" \"$loc\"; exit 0;; esac;; esac; done'"
        let muxPrefix = Array(SSHArguments.monitorSession(configuration, controlPath: controlPath).dropLast(2))
        // Do NOT set LC_ALL=C in probe environment, because /etc/ssh/ssh_config `SendEnv LC_*`
        // would forward LC_ALL=C to the remote server!
        let cleanEnv = ["PATH": "/usr/bin:/bin", "SSH_ASKPASS_REQUIRE": "never"]
        guard let token = runQuickMuxCommand(
            muxPrefix + ["-o", "SendEnv=-LC_*", "-o", "SendEnv=-LANG", configuration.host, probeScript],
            environment: cleanEnv,
            timeout: 0.45
        ), !token.isEmpty else {
            return nil
        }
        if token == "KEEP" {
            RemoteLocaleCache.shared.set(cacheKey, result: .keep)
            return nil
        }
        guard Self.isValidLocaleIdentifier(token) else {
            return nil
        }

        // Verify whether remote sshd actually honors `SendEnv=LANG`. If `AcceptEnv` is disabled
        // on the server, `locale charmap` remains US-ASCII/ANSI_X3.4-1968 and we bootstrap `$SHELL -l`.
        let verifyOutput = runQuickMuxCommand(
            muxPrefix + ["-o", "SendEnv=-LC_*", "-o", "SendEnv=LANG", configuration.host, "sh -c 'locale charmap 2>/dev/null'"],
            environment: ["PATH": "/usr/bin:/bin", "LANG": token, "SSH_ASKPASS_REQUIRE": "never"],
            timeout: 0.3
        )
        let negotiated: RemoteLocaleNegotiation
        if let verifyOutput, verifyOutput.uppercased() == "UTF-8" || verifyOutput.uppercased() == "UTF8" {
            negotiated = RemoteLocaleNegotiation(locale: token, requiresBootstrap: false)
        } else {
            negotiated = RemoteLocaleNegotiation(locale: token, requiresBootstrap: !hasCustomRemoteCommand())
        }
        RemoteLocaleCache.shared.set(cacheKey, result: .negotiated(negotiated))
        return negotiated
    }

}
#endif
