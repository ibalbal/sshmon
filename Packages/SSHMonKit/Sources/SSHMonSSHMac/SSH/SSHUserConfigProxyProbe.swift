#if os(macOS)
import SSHMonCore
import Foundation

/// Detects whether the user's own OpenSSH configuration (~/.ssh/config, /etc/ssh/ssh_config)
/// already defines a ProxyCommand / ProxyJump for a host. The TUN bypass must never override
/// a proxy the user configured, so callers skip injecting `direct-dial` in that case.
public enum SSHUserConfigProxyProbe {
    private struct CacheEntry {
        let value: Bool
        let expires: Date
    }

    /// Lock-protected, size-bounded TTL cache shared across concurrent probes.
    private final class ProbeCache: @unchecked Sendable {
        static let capacity = 256
        static let ttl: TimeInterval = 30
        private let lock = NSLock()
        private var entries: [String: CacheEntry] = [:]

        func value(for key: String, now: Date) -> Bool? {
            lock.lock()
            defer { lock.unlock() }
            guard let hit = entries[key] else { return nil }
            guard hit.expires > now else {
                entries.removeValue(forKey: key)
                return nil
            }
            return hit.value
        }

        func store(_ value: Bool, for key: String, now: Date) {
            lock.lock()
            defer { lock.unlock() }
            if entries.count >= Self.capacity {
                entries = entries.filter { $0.value.expires > now }
                if entries.count >= Self.capacity,
                   let oldest = entries.min(by: { $0.value.expires < $1.value.expires })?.key {
                    entries.removeValue(forKey: oldest)
                }
            }
            entries[key] = CacheEntry(value: value, expires: now.addingTimeInterval(Self.ttl))
        }
    }

    /// Thread-safe accumulator for the reader thread; survives a probe timeout without races.
    private final class OutputBox: @unchecked Sendable {
        static let limit = 256 * 1_024
        private let lock = NSLock()
        private var storage = Data()

        func set(_ data: Data) {
            lock.lock()
            storage = data.prefix(Self.limit)
            lock.unlock()
        }

        var data: Data {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private static let cache = ProbeCache()

    /// Parses `ssh -G` output and reports whether an effective ProxyCommand or ProxyJump is set.
    public static func outputDefinesProxy(_ output: String) -> Bool {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let space = line.firstIndex(of: " ") else { continue }
            let key = line[..<space].lowercased()
            guard key == "proxycommand" || key == "proxyjump" else { continue }
            let value = line[line.index(after: space)...].trimmingCharacters(in: .whitespaces)
            if !value.isEmpty && value.lowercased() != "none" { return true }
        }
        return false
    }

    /// Returns true when the user's ssh config defines a proxy for `host`, or when it cannot be
    /// determined (fail safe: do not override something we could not inspect).
    /// Blocks up to 2s (spawns `ssh -G`): never call on the main thread; use `definesProxyAsync`.
    public static func definesProxy(host: String, username: String?) -> Bool {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return false }
        let user = username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let key = user + "@" + trimmedHost
        if let hit = cache.value(for: key, now: Date()) {
            return hit
        }
        let value = runProbe(host: trimmedHost, username: user)
        cache.store(value, for: key, now: Date())
        return value
    }

    /// Runs the probe off the calling actor so UI threads are never blocked by `ssh -G`
    /// (e.g. slow `Match exec` rules in the user's config).
    public static func definesProxyAsync(host: String, username: String?) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            definesProxy(host: host, username: username)
        }.value
    }

    private static func runProbe(host: String, username: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        var args = ["-G"]
        if !username.isEmpty { args += ["-l", username] }
        args += ["--", host]
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
            return true
        }
        // Close the parent's write end immediately so the reader sees EOF when ssh exits
        // instead of hanging on our own descriptor.
        try? pipe.fileHandleForWriting.close()
        let box = OutputBox()
        let done = DispatchSemaphore(value: 0)
        let reader = pipe.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async {
            box.set(reader.readDataToEndOfFile())
            try? reader.close()
            done.signal()
        }
        if done.wait(timeout: .now() + .seconds(2)) == .timedOut {
            process.terminate()
            process.waitUntilExit()
            return true
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return true }
        return outputDefinesProxy(String(decoding: box.data, as: UTF8.self))
    }
}
#endif
