#if os(macOS)
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class SSHHardwareCryptoAndEphemeralAgentTests: XCTestCase {
    private final class InMemoryCredentialsStore: CredentialsStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var map: [String: String] = [:]

        func read(reference: String) throws -> String? {
            lock.withLock { map[reference] }
        }
        func save(_ secret: String, reference: String) throws {
            lock.withLock { map[reference] = secret }
        }
        func delete(reference: String) throws {
            _ = lock.withLock { map.removeValue(forKey: reference) }
        }
        func delete(prefix: String) throws {
            lock.withLock {
                for key in map.keys where key.hasPrefix(prefix) { map.removeValue(forKey: key) }
            }
        }
    }

    func testSecureEnclaveP256KeyGenAndEphemeralAgentZeroDiskKeySigning() throws {
        let store = InMemoryCredentialsStore()
        let seManager = SecureEnclaveKeyManager(provider: SoftwareP256EnclaveTestProvider())

        let serverID = UUID()
        let seURI = ServerDefinition.secureEnclavePrivateKeyPath(for: serverID)
        let generatedSE = try seManager.generateKey(keyURI: seURI, comment: "se-touchid-test", credentialStore: store)
        XCTAssertTrue(generatedSE.publicKey.hasPrefix("ecdsa-sha2-nistp256 "))
        XCTAssertTrue(generatedSE.fingerprint.hasPrefix("SHA256:"))

        // Verify RFC 5656 OpenSSH wire signature against CryptoKit P256.Signing.PublicKey
        let challenge = Data("ssh-session-handshake-payload-0123456789".utf8)
        let wireSig = try seManager.signRawSSHData(
            keyURI: seURI,
            data: challenge,
            allowUserInteraction: true,
            credentialStore: store
        )
        try Self.verifyOpenSSHECDSAP256WireSignature(publicKeyLine: generatedSE.publicKey, message: challenge, wireSignature: wireSig)

        // Build an unencrypted OpenSSH Ed25519 PEM in memory for `keychain://server/<id>` (zero private key files on disk!)
        let edPriv = Curve25519.Signing.PrivateKey()
        let edPEM = Self.encodeUnencryptedOpenSSHEd25519PEM(privateKey: edPriv, comment: "kc-ed25519")
        let kcServerID = UUID()
        try store.saveSSHPrivateKey(edPEM, for: kcServerID)

        let sockDir = URL(fileURLWithPath: "/tmp").appendingPathComponent("sm-ag-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sockDir) }

        let cfg = SSHConnectionConfiguration(
            identifier: kcServerID.uuidString,
            host: "10.0.0.12",
            username: "ubuntu",
            port: 22,
            authentication: .privateKey,
            identityFile: ServerDefinition.keychainPrivateKeyPath(for: kcServerID),
            usesSSHConfig: false,
            engineMode: .systemOpenSSH
        )

        let agent = try XCTUnwrap(SSHEphemeralAgentServer.makeIfNeeded(
            configuration: cfg,
            directory: sockDir,
            credentialStore: store
        ))
        defer { agent.stop() }

        // Ensure directory ONLY contains the 0600 AF_UNIX socket and ZERO private key files!
        let dirContents = try FileManager.default.contentsOfDirectory(atPath: sockDir.path)
        XCTAssertEqual(dirContents.count, 1)
        let sockAttrs = try FileManager.default.attributesOfItem(atPath: agent.socketPath)
        XCTAssertEqual((sockAttrs[.posixPermissions] as? NSNumber)?.uint16Value, 0o600)

        // Verify SSHArguments wires `-o IdentityAgent=<sock> -o IdentityFile=/dev/null` and persistent session command
        var tmuxCfg = cfg
        tmuxCfg.persistentSessionMode = .tmux
        tmuxCfg.persistentSessionName = "dev-work"
        let masterArgs = SSHArguments.interactiveMaster(
            tmuxCfg,
            controlPath: sockDir.appendingPathComponent("mux.sock").path,
            ephemeralAgentSocketPath: agent.socketPath
        )
        XCTAssertTrue(masterArgs.contains("IdentityAgent=\(agent.socketPath)"))
        XCTAssertTrue(masterArgs.contains("/dev/null"))

        let sessionArgs = SSHArguments.interactiveSession(
            tmuxCfg,
            controlPath: sockDir.appendingPathComponent("mux.sock").path
        )
        XCTAssertTrue(sessionArgs.contains("-tt"))
        XCTAssertTrue(sessionArgs.last?.contains("tmux new-session -A -s \"dev-work\"") == true)

        // Connect to ephemeral AF_UNIX agent using standard SSH agent protocol (11 -> 12, 13 -> 14)
        let clientFD: Int32
        do {
            clientFD = try Self.connectUnixSocket(path: agent.socketPath)
        } catch let err as NSError where err.domain == NSPOSIXErrorDomain && err.code == Int(EPERM) {
            var pair: [Int32] = [-1, -1]
            XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
            clientFD = pair[0]
            agent.serveConnectedSocketForTesting(fd: pair[1])
        }
        defer { _ = Darwin.close(clientFD) }

        // 1) Request identities
        XCTAssertTrue(Self.writeAgentFrame(fd: clientFD, payload: Data([11])))
        let idReply = try XCTUnwrap(Self.readAgentFrame(fd: clientFD))
        XCTAssertEqual(idReply.first, 12)
        var cursor = 1
        let count = try XCTUnwrap(SSHEphemeralAgentServer.readUInt32(from: idReply, cursor: &cursor))
        XCTAssertEqual(count, 1)
        let keyBlob = try XCTUnwrap(SSHEphemeralAgentServer.readSSHBytes(from: idReply, cursor: &cursor))

        // 2) Request signature & cryptographically verify with `edPriv.publicKey`!
        var signReq = Data([13])
        SecureEnclaveKeyManager.appendSSHString(keyBlob, to: &signReq)
        SecureEnclaveKeyManager.appendSSHString(challenge, to: &signReq)
        SSHEphemeralAgentServer.appendUInt32(0, to: &signReq)
        XCTAssertTrue(Self.writeAgentFrame(fd: clientFD, payload: signReq))

        let signReply = try XCTUnwrap(Self.readAgentFrame(fd: clientFD))
        XCTAssertEqual(signReply.first, 14)
        var sigCursor = 1
        let outerSig = try XCTUnwrap(SSHEphemeralAgentServer.readSSHBytes(from: signReply, cursor: &sigCursor))
        var innerCursor = 0
        let algo = try XCTUnwrap(SSHEphemeralAgentServer.readSSHBytes(from: outerSig, cursor: &innerCursor))
        let rawEdSig = try XCTUnwrap(SSHEphemeralAgentServer.readSSHBytes(from: outerSig, cursor: &innerCursor))
        XCTAssertEqual(String(decoding: algo, as: UTF8.self), "ssh-ed25519")
        XCTAssertTrue(edPriv.publicKey.isValidSignature(rawEdSig, for: challenge))
    }

    func testClientSSHInProcessRegistryIsolationPreservesDirectBuildDaemonContract() {
        final class DummyBackend: SSHInProcessCoreBackend, @unchecked Sendable {
            func initialize(stateDirectory: String) throws {}
            func meshCall(requestJSON: String) -> String { #"{"ok":true}"# }
            func respondPrompt(promptID: String, approved: Bool) -> Bool { true }
            func startCollector(requestJSON: String) -> Int64 { 0 }
            func pollCollector(handle: Int64, timeoutMs: Int32) -> String { "" }
            func setCollectorDetail(handle: Int64, detailActive: Bool) -> Bool { true }
            func stopCollector(handle: Int64) {}
            func execScript(requestJSON: String) -> String { "" }
            func openTerminal(requestJSON: String) -> Int64 { 0 }
            func readTerminal(handle: Int64, timeoutMs: Int32) -> InProcessTerminalReadEvent { .timeout }
            func writeTerminal(handle: Int64, data: [UInt8]) -> Int32 { 0 }
            func resizeTerminal(handle: Int64, cols: Int32, rows: Int32) -> Int32 { 0 }
            func closeTerminal(handle: Int64) {}
            func openSFTPFD(requestJSON: String) throws -> Int32 { -1 }
        }

        let prevFull = SSHInProcessCoreRegistry.shared.backend
        let prevClient = SSHInProcessCoreRegistry.shared.clientSSHBackend
        defer {
            SSHInProcessCoreRegistry.shared.backend = prevFull
            SSHInProcessCoreRegistry.shared.clientSSHBackend = prevClient
        }

        SSHInProcessCoreRegistry.shared.backend = nil
        SSHInProcessCoreRegistry.shared.clientSSHBackend = DummyBackend()

        XCTAssertFalse(SSHInProcessCoreRegistry.shared.isAvailable, "Full Mesh in-process backend remains false on Direct builds")
        XCTAssertTrue(SSHInProcessCoreRegistry.shared.isClientSSHAvailable, "Client SSH/SFTP/Monitor in-process backend is active")
        XCTAssertNoThrow(try InProcessSSHClient.currentClientSSH())
    }

    // MARK: - Helpers

    private static func verifyOpenSSHECDSAP256WireSignature(publicKeyLine: String, message: Data, wireSignature: Data) throws {
        let pubBlob = try XCTUnwrap(SSHEphemeralAgentServer.decodeAuthorizedKeyBlob(publicKeyLine))
        var pubCur = 0
        _ = try XCTUnwrap(SSHEphemeralAgentServer.readSSHBytes(from: pubBlob, cursor: &pubCur)) // ecdsa-sha2-nistp256
        _ = try XCTUnwrap(SSHEphemeralAgentServer.readSSHBytes(from: pubBlob, cursor: &pubCur)) // nistp256
        let x963 = try XCTUnwrap(SSHEphemeralAgentServer.readSSHBytes(from: pubBlob, cursor: &pubCur))
        let pubKey = try P256.Signing.PublicKey(x963Representation: x963)

        var sigCur = 0
        let algo = try XCTUnwrap(SSHEphemeralAgentServer.readSSHBytes(from: wireSignature, cursor: &sigCur))
        XCTAssertEqual(String(decoding: algo, as: UTF8.self), "ecdsa-sha2-nistp256")
        let inner = try XCTUnwrap(SSHEphemeralAgentServer.readSSHBytes(from: wireSignature, cursor: &sigCur))
        var rsCur = 0
        let rMPInt = try XCTUnwrap(SSHEphemeralAgentServer.readSSHBytes(from: inner, cursor: &rsCur))
        let sMPInt = try XCTUnwrap(SSHEphemeralAgentServer.readSSHBytes(from: inner, cursor: &rsCur))

        func pad32(_ raw: Data) -> Data {
            var b = Array(raw)
            while b.count > 32 && b.first == 0 { b.removeFirst() }
            if b.count < 32 { b = Array(repeating: 0, count: 32 - b.count) + b }
            return Data(b)
        }
        let rawSig = try P256.Signing.ECDSASignature(rawRepresentation: pad32(rMPInt) + pad32(sMPInt))
        XCTAssertTrue(pubKey.isValidSignature(rawSig, for: message))
    }

    private static func encodeUnencryptedOpenSSHEd25519PEM(privateKey: Curve25519.Signing.PrivateKey, comment: String) -> String {
        let rawPub = Data(privateKey.publicKey.rawRepresentation)
        let rawSeed = Data(privateKey.rawRepresentation)

        var pubBlob = Data()
        SecureEnclaveKeyManager.appendSSHString(Data("ssh-ed25519".utf8), to: &pubBlob)
        SecureEnclaveKeyManager.appendSSHString(rawPub, to: &pubBlob)

        var privSection = Data()
        let check: UInt32 = 0xA1B2C3D4
        SSHEphemeralAgentServer.appendUInt32(check, to: &privSection)
        SSHEphemeralAgentServer.appendUInt32(check, to: &privSection)
        SecureEnclaveKeyManager.appendSSHString(Data("ssh-ed25519".utf8), to: &privSection)
        SecureEnclaveKeyManager.appendSSHString(rawPub, to: &privSection)
        SecureEnclaveKeyManager.appendSSHString(rawSeed + rawPub, to: &privSection)
        SecureEnclaveKeyManager.appendSSHString(Data(comment.utf8), to: &privSection)
        var padByte: UInt8 = 1
        while privSection.count % 8 != 0 {
            privSection.append(padByte)
            padByte &+= 1
        }

        var body = Data("openssh-key-v1\0".utf8)
        SecureEnclaveKeyManager.appendSSHString(Data("none".utf8), to: &body)
        SecureEnclaveKeyManager.appendSSHString(Data("none".utf8), to: &body)
        SecureEnclaveKeyManager.appendSSHString(Data(), to: &body)
        SSHEphemeralAgentServer.appendUInt32(1, to: &body)
        SecureEnclaveKeyManager.appendSSHString(pubBlob, to: &body)
        SecureEnclaveKeyManager.appendSSHString(privSection, to: &body)

        return "-----BEGIN OPENSSH PRIVATE KEY-----\n\(body.base64EncodedString())\n-----END OPENSSH PRIVATE KEY-----\n"
    }

    private static func connectUnixSocket(path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var addr = try SSHLocalWire.address(path)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            _ = Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return fd
    }

    private static func writeAgentFrame(fd: Int32, payload: Data) -> Bool {
        var frame = Data()
        SSHEphemeralAgentServer.appendUInt32(UInt32(payload.count), to: &frame)
        frame.append(payload)
        return frame.withUnsafeBytes { ptr in
            Darwin.write(fd, ptr.baseAddress!, frame.count) == frame.count
        }
    }

    private static func readAgentFrame(fd: Int32) -> Data? {
        var hdr = Data(count: 4)
        let hr = hdr.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, 4) }
        guard hr == 4 else { return nil }
        var c = 0
        guard let len = SSHEphemeralAgentServer.readUInt32(from: hdr, cursor: &c), len > 0 else { return nil }
        var body = Data(count: Int(len))
        var off = 0
        while off < Int(len) {
            let n = body.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!.advanced(by: off), Int(len) - off) }
            if n <= 0 { return nil }
            off += n
        }
        return body
    }
}
#endif
