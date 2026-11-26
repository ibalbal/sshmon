#if os(macOS)
import Darwin
import Foundation
import SSHMonCore

extension SSHInteractiveConnection {
    public func checkAlive() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [self] in
                lock.lock()
                let canCheck = !stopped && started
                lock.unlock()
                guard canCheck, master.isRunning, FileManager.default.fileExists(atPath: controlPath) else {
                    continuation.resume(returning: false)
                    return
                }
                let alive = (try? checkMasterReady()) ?? false
                continuation.resume(returning: alive)
            }
        }
    }

    public func makeSFTPSubsystemProcess() throws -> (process: Process, input: Pipe, output: Pipe, error: Pipe) {
        try checkCancellation()
        guard started, master.isRunning, FileManager.default.fileExists(atPath: controlPath) else {
            throw SSHError.connectionFailed
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = SSHArguments.sftpSubsystem(configuration, controlPath: controlPath)
        var environment = ProcessInfo.processInfo.environment
        for key in Array(environment.keys) where key.hasPrefix("SSHMON_ASKPASS_") || key == "SSH_ASKPASS" {
            environment.removeValue(forKey: key)
        }
        environment["LC_ALL"] = "C"
        environment["SSH_ASKPASS_REQUIRE"] = "never"
        proc.environment = environment
        let input = Pipe()
        let output = Pipe()
        let err = Pipe()
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        proc.standardInput = input
        proc.standardOutput = output
        proc.standardError = err
        return (proc, input, output, err)
    }

    /// Queries the live working directory of the interactive PTY shell sharing this private
    /// SSH mux master without writing anything into the user's terminal or shell history.
    public func probeInteractiveDirectory() async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                lock.lock()
                let canProbe = !stopped && started
                lock.unlock()
                guard canProbe, master.isRunning, FileManager.default.fileExists(atPath: controlPath) else {
                    continuation.resume(returning: nil)
                    return
                }
                let script = #"sh -c 'me=$$; sshd_pid=$PPID; if [ -d /proc ]; then p=$me; while [ "$p" -gt 1 ] 2>/dev/null; do comm=$(cat "/proc/$p/comm" 2>/dev/null); case "$comm" in sshd*) sshd_pid=$p; break ;; esac; read -r line < "/proc/$p/stat" 2>/dev/null || break; rest=${line##*) }; set -- $rest; next=$2; [ -n "$next" ] && [ "$next" != "$p" ] || break; p=$next; done; best=""; children=$(cat "/proc/$sshd_pid/task/$sshd_pid/children" 2>/dev/null); if [ -n "$children" ]; then for sp in $children; do [ "$sp" = "$me" ] && continue; read -r line < "/proc/$sp/stat" 2>/dev/null || continue; rest=${line##*) }; set -- $rest; if [ -n "$5" ] && [ "$5" != "0" ]; then tpgid=$6; if [ -n "$tpgid" ] && [ "$tpgid" -gt 0 ] 2>/dev/null && [ -e "/proc/$tpgid/cwd" ]; then best=$(readlink "/proc/$tpgid/cwd" 2>/dev/null); fi; if [ -z "$best" ] && [ -e "/proc/$sp/cwd" ]; then best=$(readlink "/proc/$sp/cwd" 2>/dev/null); fi; [ -n "$best" ] && break; fi; done; fi; if [ -z "$best" ]; then for d in /proc/[0-9]*; do sp=${d#/proc/}; [ "$sp" = "$me" ] && continue; read -r line < "$d/stat" 2>/dev/null || continue; rest=${line##*) }; set -- $rest; [ "$2" = "$sshd_pid" ] || continue; if [ -n "$5" ] && [ "$5" != "0" ]; then tpgid=$6; if [ -n "$tpgid" ] && [ "$tpgid" -gt 0 ] 2>/dev/null && [ -e "/proc/$tpgid/cwd" ]; then best=$(readlink "/proc/$tpgid/cwd" 2>/dev/null); fi; if [ -z "$best" ] && [ -e "$d/cwd" ]; then best=$(readlink "$d/cwd" 2>/dev/null); fi; [ -n "$best" ] && break; fi; done; fi; if [ -n "$best" ]; then printf "%s" "$best"; exit 0; fi; fi; if command -v pgrep >/dev/null 2>&1 && command -v lsof >/dev/null 2>&1; then for sp in $(pgrep -P "$sshd_pid" 2>/dev/null); do [ "$sp" = "$me" ] && continue; cwd=$(lsof -n -P -a -p "$sp" -d cwd -Fn 2>/dev/null | sed -n "s/^n//p" | head -n 1); if [ -n "$cwd" ]; then printf "%s" "$cwd"; exit 0; fi; done; fi; pwd'"#
                let muxPrefix = Array(SSHArguments.monitorSession(configuration, controlPath: controlPath).dropLast(2))
                let cleanEnv = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C", "SSH_ASKPASS_REQUIRE": "never"]
                let raw = runQuickMuxCommand(
                    muxPrefix + [configuration.host, script],
                    environment: cleanEnv,
                    timeout: 0.85,
                    maxBytes: 4_096
                )
                let cleaned = raw.map { SSHOutputSanitizer.clean($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                if let cleaned, cleaned.hasPrefix("/") {
                    continuation.resume(returning: cleaned)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Measures steady-state SSH tunnel round-trip latency in milliseconds using a
    /// persistent multiplexed 1-byte `cat` echo channel over `controlPath`.
    public func measureRoundTripLatencyMilliseconds() async -> Int? {
        if Task.isCancelled { return nil }
        return await withCheckedContinuation { continuation in
            rttQueue.async { [self] in
                continuation.resume(returning: measureRTTOnQueue())
            }
        }
    }

    private static func sanitizedRTTProbeEnvironment(
        _ base: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var environment = base
        for key in Array(environment.keys) where key.hasPrefix("SSHMON_ASKPASS_") || key == "SSH_ASKPASS" || key.hasPrefix("LC_") || key == "LANG" {
            environment.removeValue(forKey: key)
        }
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["LC_ALL"] = "C"
        environment["SSH_ASKPASS_REQUIRE"] = "never"
        return environment
    }

    private func canRunRTTProbe() -> Bool {
        lock.lock()
        let active = !stopped && started
        lock.unlock()
        return active && master.isRunning && FileManager.default.fileExists(atPath: controlPath)
    }

    private func measureRTTOnQueue() -> Int? {
        guard canRunRTTProbe() else {
            tearDownRTTProbeOnQueue()
            return nil
        }

        if rttProbeProcess == nil || rttProbeProcess?.isRunning != true {
            guard spawnAndWarmUpRTTProbeOnQueue() else {
                tearDownRTTProbeOnQueue()
                return nil
            }
        }

        guard canRunRTTProbe(),
              let proc = rttProbeProcess, proc.isRunning,
              let input = rttProbeInput,
              let output = rttProbeOutput,
              let err = rttProbeError else {
            tearDownRTTProbeOnQueue()
            return nil
        }

        let inHandle = input.fileHandleForWriting
        let outHandle = output.fileHandleForReading
        let errHandle = err.fileHandleForReading
        let measuredNs: UInt64? = withExtendedLifetime((input, output, err, inHandle, outHandle, errHandle)) {
            performSingleByteEchoNanoseconds(
                inFD: inHandle.fileDescriptor,
                outFD: outHandle.fileDescriptor,
                errFD: errHandle.fileDescriptor,
                timeoutMs: 2_500
            )
        }

        guard let measuredNs else {
            tearDownRTTProbeOnQueue()
            return nil
        }
        return max(1, Int((measuredNs + 500_000) / 1_000_000))
    }

    private func spawnAndWarmUpRTTProbeOnQueue() -> Bool {
        tearDownRTTProbeOnQueue()
        guard canRunRTTProbe() else { return false }

        let proc = Process()
        let input = Pipe()
        let output = Pipe()
        let err = Pipe()

        let inHandle = input.fileHandleForWriting
        let outHandle = output.fileHandleForReading
        let errHandle = err.fileHandleForReading
        let inFD = inHandle.fileDescriptor
        let outFD = outHandle.fileDescriptor
        let errFD = errHandle.fileDescriptor
        guard inFD >= 0, outFD >= 0, errFD >= 0 else {
            Self.closeAllPipeEnds(input: input, output: output, error: err)
            return false
        }

        _ = fcntl(inFD, F_SETNOSIGPIPE, 1)
        let outFlags = fcntl(outFD, F_GETFL)
        if outFlags >= 0 {
            _ = fcntl(outFD, F_SETFL, outFlags | O_NONBLOCK)
        }
        let errFlags = fcntl(errFD, F_GETFL)
        if errFlags >= 0 {
            _ = fcntl(errFD, F_SETFL, errFlags | O_NONBLOCK)
        }

        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        proc.arguments = Array(SSHArguments.monitorSession(configuration, controlPath: controlPath).dropLast(2))
            + ["-T", configuration.host, "cat"]
        proc.environment = Self.sanitizedRTTProbeEnvironment()
        proc.standardInput = input
        proc.standardOutput = output
        proc.standardError = err

        lock.lock()
        guard !stopped && started else {
            lock.unlock()
            Self.closeAllPipeEnds(input: input, output: output, error: err)
            return false
        }
        do {
            try proc.run()
            rttActiveProcessSnapshot = proc
        } catch {
            lock.unlock()
            Self.closeAllPipeEnds(input: input, output: output, error: err)
            return false
        }
        lock.unlock()

        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()

        rttProbeProcess = proc
        rttProbeInput = input
        rttProbeOutput = output
        rttProbeError = err

        // Perform initial 1-byte warmup echo so mux channel setup & remote exec latency
        // is excluded from steady-state RTT measurements.
        let warmedUp = withExtendedLifetime((input, output, err, inHandle, outHandle, errHandle)) {
            performSingleByteEchoNanoseconds(
                inFD: inHandle.fileDescriptor,
                outFD: outHandle.fileDescriptor,
                errFD: errHandle.fileDescriptor,
                timeoutMs: 2_500
            ) != nil
        }
        return warmedUp && proc.isRunning
    }

    private func performSingleByteEchoNanoseconds(
        inFD: Int32,
        outFD: Int32,
        errFD: Int32,
        timeoutMs: Int32
    ) -> UInt64? {
        guard inFD >= 0, outFD >= 0 else { return nil }
        if errFD >= 0 {
            _ = Self.drainNonBlocking(fd: errFD)
        }
        guard Self.drainNonBlocking(fd: outFD) else { return nil }

        let t0 = DispatchTime.now().uptimeNanoseconds
        var probeByte: UInt8 = 0x0A
        let written: Int = withUnsafePointer(to: &probeByte) { ptr in
            while true {
                let count = Darwin.write(inFD, ptr, 1)
                if count < 0 && errno == EINTR { continue }
                return count
            }
        }
        guard written == 1 else { return nil }

        let deadlineNs = t0 + UInt64(max(1, timeoutMs)) * 1_000_000
        var readBuffer = [UInt8](repeating: 0, count: 64)
        while true {
            lock.lock()
            let isStopped = stopped
            lock.unlock()
            if isStopped { return nil }

            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs >= deadlineNs { return nil }
            let remainingMs = Int32(max(1, min(Int64(Int32.max), Int64((deadlineNs - nowNs + 999_999) / 1_000_000))))

            var pfd = pollfd(fd: outFD, events: Int16(POLLIN), revents: 0)
            let pollCount = Darwin.poll(&pfd, 1, remainingMs)
            if pollCount < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if pollCount == 0 {
                return nil
            }
            if (pfd.revents & Int16(POLLNVAL)) != 0 {
                return nil
            }
            if (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                let readCount: Int = readBuffer.withUnsafeMutableBytes { raw in
                    guard let base = raw.baseAddress else { return -1 }
                    while true {
                        let count = Darwin.read(outFD, base, raw.count)
                        if count < 0 && errno == EINTR { continue }
                        return count
                    }
                }
                if readCount > 0 {
                    let t1 = DispatchTime.now().uptimeNanoseconds
                    return t1 >= t0 ? (t1 - t0) : 0
                }
                if readCount == 0 {
                    return nil
                }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    continue
                }
                return nil
            }
        }
    }

    /// Drains any pending bytes on a non-blocking pipe FD. Returns `false` on EOF or fatal error.
    private static func drainNonBlocking(fd: Int32) -> Bool {
        guard fd >= 0 else { return false }
        var scratch = [UInt8](repeating: 0, count: 512)
        var totalDrained = 0
        while totalDrained <= 65_536 {
            let count: Int = scratch.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let n = Darwin.read(fd, base, raw.count)
                    if n < 0 && errno == EINTR { continue }
                    return n
                }
            }
            if count > 0 {
                totalDrained += count
                continue
            }
            if count == 0 {
                return false
            }
            if errno == EAGAIN || errno == EWOULDBLOCK {
                return true
            }
            return false
        }
        return false
    }

    private static func closeAllPipeEnds(input: Pipe, output: Pipe, error: Pipe) {
        try? input.fileHandleForReading.close()
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? error.fileHandleForReading.close()
        try? error.fileHandleForWriting.close()
    }

    func tearDownRTTProbeOnQueue() {
        lock.lock()
        rttActiveProcessSnapshot = nil
        lock.unlock()

        let proc = rttProbeProcess
        let input = rttProbeInput
        let output = rttProbeOutput
        let err = rttProbeError

        rttProbeProcess = nil
        rttProbeInput = nil
        rttProbeOutput = nil
        rttProbeError = nil

        try? input?.fileHandleForWriting.close()
        try? output?.fileHandleForReading.close()
        try? err?.fileHandleForReading.close()

        if let proc, proc.isRunning {
            proc.terminate()
            let pid = proc.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) {
                if proc.isRunning && pid > 1 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }
    }
}
#endif
