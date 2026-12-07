#if os(macOS)
import SSHMonCore
import Foundation
import Darwin
import Security

/// Length-prefixed, bounded local IPC. Directory permissions and nonce are supplemented
/// by kernel peer identity, helper executable path, parent PID, and code-signature hash.
enum SSHLocalWire {
    static let maximumMessage = 32_768

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        let bytes = Array(path.utf8) + [0]
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count <= capacity else { throw SSHError.ipcFailure }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            destination.copyBytes(from: bytes)
        }
        return address
    }

    static func connect(_ descriptor: Int32, path: String) throws {
        var value = try address(path)
        let result = withUnsafePointer(to: &value) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { throw SSHError.ipcFailure }
    }

    static func write<T: Encodable>(_ value: T, to descriptor: Int32) throws {
        let body = try JSONEncoder().encode(value)
        guard body.count <= maximumMessage else { throw SSHError.ipcFailure }
        var length = UInt32(body.count).bigEndian
        let prefix = withUnsafeBytes(of: &length) { Data($0) }
        try sendAll(prefix + body, to: descriptor)
    }

    static func read<T: Decodable>(_ type: T.Type, from descriptor: Int32) throws -> T {
        let prefix = try readExact(4, from: descriptor)
        let length = prefix.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard length > 0, length <= maximumMessage else { throw SSHError.ipcFailure }
        return try JSONDecoder().decode(type, from: readExact(Int(length), from: descriptor))
    }

    static func configure(_ descriptor: Int32) throws {
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw SSHError.ipcFailure
        }
        var timeout = timeval(tv_sec: 130, tv_usec: 0)
        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    static func peer(_ descriptor: Int32) throws -> (uid: uid_t, pid: pid_t) {
        var uid: uid_t = 0; var gid: gid_t = 0
        guard getpeereid(descriptor, &uid, &gid) == 0 else { throw SSHError.ipcFailure }
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else {
            throw SSHError.ipcFailure
        }
        return (uid, pid)
    }

    private static func sendAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { throw SSHError.ipcFailure }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.send(descriptor, base.advanced(by: offset), buffer.count - offset, 0)
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw SSHError.ipcFailure }
                offset += written
            }
        }
    }

    private static func readExact(_ count: Int, from descriptor: Int32) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        try bytes.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < count {
                let amount = Darwin.recv(descriptor, buffer.baseAddress!.advanced(by: offset), count - offset, 0)
                if amount < 0 && errno == EINTR { continue }
                guard amount > 0 else { throw SSHError.ipcFailure }
                offset += amount
            }
        }
        return Data(bytes)
    }
}

enum SSHCodeIdentity {
    static func hash(at url: URL) throws -> Data {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
            throw SSHError.helperUnavailable
        }
        return try hash(code)
    }

    static func verify(pid: pid_t, expectedHash: Data) -> Bool {
        var dynamic: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid as String: pid] as CFDictionary,
                                            [], &dynamic) == errSecSuccess, let dynamic,
              SecCodeCheckValidity(dynamic, [], nil) == errSecSuccess else { return false }
        var code: SecStaticCode?
        guard SecCodeCopyStaticCode(dynamic, [], &code) == errSecSuccess, let code,
              let actual = try? hash(code) else { return false }
        return actual == expectedHash
    }

    private static func hash(_ code: SecStaticCode) throws -> Data {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let info = information as? [String: Any],
              let hash = info[kSecCodeInfoUnique as String] as? Data else { throw SSHError.helperUnavailable }
        return hash
    }
}

final class SSHAskpassServer: @unchecked Sendable {
    let token = UUID().uuidString + UUID().uuidString
    let directory: URL
    let socketPath: String
    private let helperPath: String
    private let helperHash: Data
    private let interaction: @Sendable (SSHAskpassRequest) -> SSHAskpassReply
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var clients: Set<Int32> = []
    private var sshPID: pid_t = 0
    private var acceptingStopped = false
    private var directoryRemoved = false

    init(helperURL: URL, interaction: @escaping @Sendable (SSHAskpassRequest) -> SSHAskpassReply) throws {
        helperPath = helperURL.resolvingSymlinksInPath().path
        helperHash = try SSHCodeIdentity.hash(at: helperURL)
        // A short pathname avoids Darwin's Unix-domain socket path limit.
        directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("sm-" + UUID().uuidString.prefix(8), isDirectory: true)
        socketPath = directory.appendingPathComponent("auth.sock").path
        self.interaction = interaction
        try SSHLocalResources.createAuthenticationDirectory(at: directory)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { try? FileManager.default.removeItem(at: directory); throw SSHError.ipcFailure }
        do {
            try SSHLocalWire.configure(fd)
            var value = try SSHLocalWire.address(socketPath)
            let status = withUnsafePointer(to: &value) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard status == 0 else {
                if errno == ENOSPC || errno == EDQUOT { throw SSHError.localStorageFull }
                throw (errno == EPERM || errno == EACCES) ? SSHError.ipcPermissionDenied : SSHError.ipcFailure
            }
            guard chmod(socketPath, 0o600) == 0, listen(fd, 4) == 0 else { throw SSHError.ipcFailure }
            listener = fd
        } catch {
            Darwin.close(fd); try? FileManager.default.removeItem(at: directory); throw error
        }
    }

    func start(sshPID: pid_t) {
        lock.lock()
        self.sshPID = sshPID
        let descriptor = listener
        let alreadyStopped = acceptingStopped
        lock.unlock()
        SSHOrphanSweeper.recordOwner(directory: directory, sshPID: sshPID)
        guard !alreadyStopped, descriptor >= 0 else { return }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            while true {
                let client = Darwin.accept(descriptor, nil, nil)
                if client < 0 { if errno == EINTR { continue }; break }
                do {
                    try SSHLocalWire.configure(client)
                } catch {
                    Darwin.close(client)
                    continue
                }
                lock.lock()
                if acceptingStopped { lock.unlock(); Darwin.close(client); break }
                clients.insert(client)
                lock.unlock()
                handle(client)
                lock.lock(); clients.remove(client); Darwin.close(client); lock.unlock()
            }
        }
    }

    func stopAccepting() {
        lock.lock()
        guard !acceptingStopped else { lock.unlock(); return }
        acceptingStopped = true
        let descriptor = listener; listener = -1
        if descriptor >= 0 { _ = shutdown(descriptor, SHUT_RDWR); Darwin.close(descriptor) }
        for client in clients { _ = shutdown(client, SHUT_RDWR) }
        lock.unlock()
        _ = Darwin.unlink(socketPath)
        try? FileManager.default.removeItem(atPath: socketPath)
    }

    func stop() {
        stopAccepting()
        lock.lock()
        guard !directoryRemoved else { lock.unlock(); return }
        directoryRemoved = true
        lock.unlock()
        try? FileManager.default.removeItem(at: directory)
    }

    private func handle(_ descriptor: Int32) {
        do {
            let peer = try SSHLocalWire.peer(descriptor)
            guard peer.uid == getuid() else { throw SSHError.ipcFailure }
            var info = proc_bsdinfo()
            guard proc_pidinfo(peer.pid, PROC_PIDTBSDINFO, 0, &info,
                               Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size,
                  isOwnedDescendant(parent: info.pbi_ppid) else { throw SSHError.ipcFailure }
            // The SDK's PROC_PIDPATHINFO_MAXSIZE macro is 4 * MAXPATHLEN but is
            // not imported into Swift because of the parenthesized C macro.
            var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            guard proc_pidpath(peer.pid, &buffer, UInt32(buffer.count)) > 0 else { throw SSHError.ipcFailure }
            let nullIndex = buffer.firstIndex(of: 0) ?? buffer.endIndex
            let peerPath = String(decoding: buffer[..<nullIndex].map(UInt8.init(bitPattern:)), as: UTF8.self)
            guard peerPath == helperPath,
                  SSHCodeIdentity.verify(pid: peer.pid, expectedHash: helperHash) else { throw SSHError.ipcFailure }
            let request = try SSHLocalWire.read(SSHAskpassRequest.self, from: descriptor)
            guard request.token == token, request.prompt.utf8.count <= 8_192 else { throw SSHError.ipcFailure }
            let reply = interaction(request)
            try SSHLocalWire.write(reply, to: descriptor)
        } catch {
            // No prompts, replies, or error payloads are logged here.
        }
    }

    private func isOwnedDescendant(parent: UInt32) -> Bool {
        var current = parent
        // ProxyJump may launch another ssh process. Bind the entire request to
        // this exact owned SSH process tree, not to any same-user executable.
        for _ in 0..<16 {
            if current == UInt32(sshPID) { return true }
            if current <= 1 || current == UInt32(getpid()) { return false }
            var info = proc_bsdinfo()
            guard proc_pidinfo(Int32(current), PROC_PIDTBSDINFO, 0, &info,
                               Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size,
                  info.pbi_uid == getuid(), info.pbi_ppid != current else { return false }
            current = info.pbi_ppid
        }
        return false
    }
}

public enum SSHAskpassClient {
    /// Called only by the bundled helper. Parent-process and code identity are
    /// checked by the server; helper additionally verifies its server's kernel PID.
    public static func reply(socketPath: String, token: String, expectedServerPID: pid_t,
                             prompt: String, hint: String?) throws -> String? {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw SSHError.ipcFailure }
        defer { Darwin.close(descriptor) }
        try SSHLocalWire.configure(descriptor)
        try SSHLocalWire.connect(descriptor, path: socketPath)
        let peer = try SSHLocalWire.peer(descriptor)
        guard peer.uid == getuid(), peer.pid == expectedServerPID else { throw SSHError.ipcFailure }
        try SSHLocalWire.write(SSHAskpassRequest(token: token, prompt: prompt, hint: hint), to: descriptor)
        return try SSHLocalWire.read(SSHAskpassReply.self, from: descriptor).value
    }
}
#endif
