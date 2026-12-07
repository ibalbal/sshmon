#if os(macOS)
import Darwin
import Foundation
import SSHMonCore

/// Ephemeral in-memory `AF_UNIX` SSH Agent (`draft-miller-ssh-agent`) scoped to a single
/// `systemOpenSSH` child process so `keychain://`, security-scoped bookmark, and Secure Enclave
/// `se://` keys authenticate `/usr/bin/ssh` without EVER writing private key material to disk!
public final class SSHEphemeralAgentServer: @unchecked Sendable {
    static let msgRequestIdentities: UInt8 = 11
    static let msgIdentitiesAnswer: UInt8 = 12
    static let msgSignRequest: UInt8 = 13
    static let msgSignResponse: UInt8 = 14
    static let msgFailure: UInt8 = 5

    static let rsaSha2256Flag: UInt32 = 0x02
    static let rsaSha2512Flag: UInt32 = 0x04

    struct AgentIdentityEntry: Sendable {
        var advertisedKeyBlob: Data
        var rawPublicKeyBlob: Data
        var comment: String
        var sign: @Sendable (_ data: Data, _ flags: UInt32) throws -> Data
    }

    public let socketPath: String
    private let listenFD: Int32
    private let entries: [AgentIdentityEntry]
    private let lock = NSLock()
    private var accepting = true
    private var stopped = false

    private init(socketPath: String, listenFD: Int32, entries: [AgentIdentityEntry]) {
        self.socketPath = socketPath
        self.listenFD = listenFD
        self.entries = entries
    }

    /// Creates and starts an ephemeral in-memory `AF_UNIX` agent if `configuration` uses
    /// a `keychain://`, `se://`, or security-scoped bookmark private key (or returns `nil` for plain file/password auth).
    public static func makeIfNeeded(
        configuration: SSHConnectionConfiguration,
        directory: URL,
        credentialStore: any CredentialsStoring
    ) throws -> SSHEphemeralAgentServer? {
        let effective = resolveEffectiveConfiguration(configuration)
        let rawKeyPath = effective.identityFile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowerPath = rawKeyPath.lowercased()
        let isSE = lowerPath.hasPrefix("se://")
        let isKeychain = lowerPath.hasPrefix("keychain://")
        let hasBookmark = !(effective.privateKeyBookmarkBase64?.isEmpty ?? true)
        let hasInlineOverride = !(effective.privateKeyPEMOverride?.isEmpty ?? true)

        guard isSE || isKeychain || hasBookmark || hasInlineOverride else {
            return nil
        }

        let certBlob = CredentialsStore.resolveCertificatePublicBlob(for: effective)
        var builtEntries: [AgentIdentityEntry] = []

        if isSE {
            guard let pubLine = SecureEnclaveKeyManager.shared.resolvePublicKeyLine(
                keyURI: rawKeyPath,
                fallbackPublicKey: effective.identityProfile?.publicKey,
                credentialStore: credentialStore
            ),
            let rawPubBlob = Self.decodeAuthorizedKeyBlob(pubLine) else {
                throw SSHError.localPreparationFailed("无法读取安全隔区（Secure Enclave）公钥元数据。")
            }
            let allowUI = effective.allowsAuthenticationInteraction
            let signClosure: @Sendable (Data, UInt32) throws -> Data = { data, _ in
                try SecureEnclaveKeyManager.shared.signRawSSHData(
                    keyURI: rawKeyPath,
                    data: data,
                    allowUserInteraction: allowUI,
                    credentialStore: credentialStore
                )
            }
            if let certBlob {
                builtEntries.append(AgentIdentityEntry(
                    advertisedKeyBlob: certBlob,
                    rawPublicKeyBlob: rawPubBlob,
                    comment: rawKeyPath + "-cert",
                    sign: signClosure
                ))
            }
            builtEntries.append(AgentIdentityEntry(
                advertisedKeyBlob: rawPubBlob,
                rawPublicKeyBlob: rawPubBlob,
                comment: rawKeyPath,
                sign: signClosure
            ))
        } else {
            guard let pem = CredentialsStore.resolveIdentityOrKeychainPEM(
                for: effective,
                credentialStore: credentialStore
            ), !pem.isEmpty else {
                throw SSHError.localPreparationFailed("无法从钥匙串或安全书签读取 SSH 私钥。")
            }
            let parsed = try Self.parseInMemoryOpenSSHKey(pem: pem)
            if let certBlob {
                builtEntries.append(AgentIdentityEntry(
                    advertisedKeyBlob: certBlob,
                    rawPublicKeyBlob: parsed.rawPublicKeyBlob,
                    comment: parsed.comment + "-cert",
                    sign: parsed.sign
                ))
            }
            builtEntries.append(parsed)
        }

        let sockPath = directory.appendingPathComponent("ag-\(UUID().uuidString.prefix(8).lowercased()).sock").path
        var addr = try SSHLocalWire.address(sockPath)
        _ = Darwin.unlink(sockPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw SSHError.localPreparationFailed("无法创建内存 SSH Agent 套接字。")
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        let prevMask = umask(0o177)
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(prevMask)

        guard bindRC == 0, Darwin.listen(fd, 8) == 0 else {
            _ = Darwin.close(fd)
            _ = Darwin.unlink(sockPath)
            throw SSHError.localPreparationFailed("无法绑定内存 SSH Agent 套接字。")
        }
        _ = Darwin.chmod(sockPath, 0o600)

        let server = SSHEphemeralAgentServer(socketPath: sockPath, listenFD: fd, entries: builtEntries)
        server.startAcceptLoop()
        return server
    }

    public func stop() {
        let shouldClose: Bool = lock.withLock {
            if stopped { return false }
            stopped = true
            accepting = false
            return true
        }
        guard shouldClose else { return }
        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        _ = Darwin.close(listenFD)
        _ = Darwin.unlink(socketPath)
    }

    deinit {
        stop()
    }

    /// Serves a pre-connected `AF_UNIX` `socketpair` descriptor using the exact same UID peer check
    /// and wire protocol handler (allowing deterministic testing inside sandboxes that forbid `connect()`).
    func serveConnectedSocketForTesting(fd: Int32) {
        let snapshotEntries = entries
        DispatchQueue.global(qos: .userInitiated).async {
            guard Self.verifySameUIDPeer(fd: fd) else {
                _ = Darwin.close(fd)
                return
            }
            Self.serveClient(fd: fd, entries: snapshotEntries)
        }
    }

    private func startAcceptLoop() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while let self {
                let canAccept = self.lock.withLock { self.accepting && !self.stopped }
                if !canAccept { break }
                var clientAddr = sockaddr_un()
                var addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(self.listenFD, $0, &addrLen)
                    }
                }
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    break
                }
                _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
                var one: Int32 = 1
                guard setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0,
                      Self.verifySameUIDPeer(fd: clientFD) else {
                    _ = Darwin.close(clientFD)
                    continue
                }
                let snapshotEntries = self.entries
                DispatchQueue.global(qos: .userInitiated).async {
                    Self.serveClient(fd: clientFD, entries: snapshotEntries)
                }
            }
        }
    }

    private static func verifySameUIDPeer(fd: Int32) -> Bool {
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0 else { return false }
        return euid == geteuid()
    }

    private static func serveClient(fd: Int32, entries: [AgentIdentityEntry]) {
        defer { _ = Darwin.close(fd) }
        while let frame = readFrame(fd: fd) {
            guard let msgType = frame.first else {
                writeFailure(fd: fd)
                continue
            }
            switch msgType {
            case msgRequestIdentities:
                var payload = Data([msgIdentitiesAnswer])
                appendUInt32(UInt32(entries.count), to: &payload)
                for entry in entries {
                    SecureEnclaveKeyManager.appendSSHString(entry.advertisedKeyBlob, to: &payload)
                    SecureEnclaveKeyManager.appendSSHString(Data(entry.comment.utf8), to: &payload)
                }
                if !writeFrame(fd: fd, payload: payload) { return }

            case msgSignRequest:
                var cursor = 1
                guard let keyBlob = readSSHBytes(from: frame, cursor: &cursor),
                      let dataToSign = readSSHBytes(from: frame, cursor: &cursor),
                      let flags = readUInt32(from: frame, cursor: &cursor) else {
                    if !writeFailure(fd: fd) { return }
                    continue
                }
                guard let matched = entries.first(where: {
                    $0.advertisedKeyBlob == keyBlob || $0.rawPublicKeyBlob == keyBlob
                }) else {
                    if !writeFailure(fd: fd) { return }
                    continue
                }
                do {
                    let sigWire = try matched.sign(dataToSign, flags)
                    var reply = Data([msgSignResponse])
                    SecureEnclaveKeyManager.appendSSHString(sigWire, to: &reply)
                    if !writeFrame(fd: fd, payload: reply) { return }
                } catch {
                    if !writeFailure(fd: fd) { return }
                }

            default:
                if !writeFailure(fd: fd) { return }
            }
        }
    }

    @discardableResult
    private static func writeFailure(fd: Int32) -> Bool {
        writeFrame(fd: fd, payload: Data([msgFailure]))
    }

    private static func readFrame(fd: Int32) -> Data? {
        guard let hdr = readExact(fd: fd, count: 4) else { return nil }
        var hdrCursor = 0
        guard let length = readUInt32(from: hdr, cursor: &hdrCursor),
              length > 0, length <= 256 * 1024 else { return nil }
        return readExact(fd: fd, count: Int(length))
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        var out = Data(count: count)
        var offset = 0
        while offset < count {
            let n = out.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: offset), count - offset)
            }
            if n > 0 { offset += n }
            else if n == 0 || errno != EINTR { return nil }
        }
        return out
    }

    private static func writeFrame(fd: Int32, payload: Data) -> Bool {
        var frame = Data(capacity: 4 + payload.count)
        appendUInt32(UInt32(payload.count), to: &frame)
        frame.append(payload)
        var offset = 0
        return frame.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return false }
            while offset < frame.count {
                let n = Darwin.write(fd, base.advanced(by: offset), frame.count - offset)
                if n > 0 { offset += n }
                else if n < 0 && errno == EINTR { continue }
                else { return false }
            }
            return true
        }
    }
}
#endif
