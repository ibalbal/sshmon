import Darwin
import Foundation
import SSHMonCore
import SSHMonMobileCore
import SSHMonSSHMac

final class MacInProcessCoreBridge: SSHInProcessCoreBackend, @unchecked Sendable {
    static let shared = MacInProcessCoreBridge()

    private let lock = NSLock()
    private var initializedStateDirectory: String?

    private init() {}

    static func defaultStateDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("SSHMon/mesh-inproc", isDirectory: true)
    }

    static func legacyDaemonStateDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("SSHMon/mesh", isDirectory: true)
    }

    static func defaultDirectClientSSHStateDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("SSHMon/ssh-inproc", isDirectory: true)
    }

    /// Migrates `identity.json` (and companion session/TOFU state) from the legacy `SSHMon/mesh`
    /// directory into `SSHMon/mesh-inproc` on first run so this Mac preserves a single `nodeId`
    /// instead of registering a duplicate self-node under the same account.
    static func migrateLegacyMeshStateIfNeeded(into targetDir: URL, legacyDir: URL? = nil) {
        let fm = FileManager.default
        let sourceDir = legacyDir ?? legacyDaemonStateDirectory()
        guard sourceDir.standardizedFileURL != targetDir.standardizedFileURL else { return }

        let targetIdentity = targetDir.appendingPathComponent("identity.json", isDirectory: false)
        let sourceIdentity = sourceDir.appendingPathComponent("identity.json", isDirectory: false)
        guard !fm.fileExists(atPath: targetIdentity.path),
              isSafeRegularUserFile(at: sourceIdentity.path) else {
            return
        }

        try? fm.createDirectory(
            at: targetDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: targetDir.path)

        let candidates = ["identity.json", "session.json", "known_peers.json", "net_prefs.json"]
        for filename in candidates {
            let src = sourceDir.appendingPathComponent(filename, isDirectory: false)
            let dst = targetDir.appendingPathComponent(filename, isDirectory: false)
            guard !fm.fileExists(atPath: dst.path), isSafeRegularUserFile(at: src.path) else { continue }
            guard let data = try? Data(contentsOf: src), !data.isEmpty else { continue }
            try? data.write(to: dst, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
        }
    }

    private static func isSafeRegularUserFile(at path: String) -> Bool {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG && st.st_uid == getuid()
    }

    @discardableResult
    static func bootstrapIfNeeded(stateDirectory: URL? = nil) -> Bool {
        if stateDirectory == nil,
           let existing = SSHInProcessCoreRegistry.shared.backend,
           !(existing is MacInProcessCoreBridge) {
            return true
        }
        let targetURL = stateDirectory ?? defaultStateDirectory()
        do {
            try shared.initialize(stateDirectory: targetURL.path)
            SSHInProcessCoreRegistry.shared.backend = shared
            return true
        } catch {
            return false
        }
    }

    /// Initializes the in-process Go `sshcore` engine for client SSH/Monitor/SFTP/Port-Forward
    /// operations in macOS Direct builds without flipping `SSHInProcessCoreRegistry.shared.backend`
    /// (so external `sshmon-netd` continues to own Mesh networking & inbound `allowHostPTY`).
    @discardableResult
    static func bootstrapDirectClientSSHIfNeeded(stateDirectory: URL? = nil) -> Bool {
        #if SSHMON_MAS
        return bootstrapIfNeeded(stateDirectory: stateDirectory)
        #else
        if stateDirectory == nil,
           let existing = SSHInProcessCoreRegistry.shared.effectiveSSHBackend,
           !(existing is MacInProcessCoreBridge) {
            return true
        }
        if stateDirectory == nil, SSHInProcessCoreRegistry.shared.isClientSSHAvailable {
            return true
        }
        let targetURL = stateDirectory ?? defaultDirectClientSSHStateDirectory()
        do {
            try shared.initialize(stateDirectory: targetURL.path)
            SSHInProcessCoreRegistry.shared.clientSSHBackend = shared
            return true
        } catch {
            return false
        }
        #endif
    }

    // MARK: - SSHInProcessCoreBackend

    func initialize(stateDirectory: String) throws {
        lock.lock()
        if initializedStateDirectory == stateDirectory {
            lock.unlock()
            return
        }
        lock.unlock()

        let fm = FileManager.default
        let dirURL = URL(fileURLWithPath: stateDirectory, isDirectory: true)
        try fm.createDirectory(
            at: dirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dirURL.path)
        if dirURL.standardizedFileURL == Self.defaultStateDirectory().standardizedFileURL {
            Self.migrateLegacyMeshStateIfNeeded(into: dirURL)
        }

        let raw = consumeCString {
            stateDirectory.withCString { SMMobile_Init($0) }
        }
        struct InitResponse: Decodable {
            var ok: Bool?
            var error: String?
        }
        if let decoded = try? JSONDecoder().decode(InitResponse.self, from: Data(raw.utf8)),
           decoded.ok == false {
            throw InProcessSSHError.bridgeError(decoded.error ?? "内建进程内 SSH 引擎初始化失败。")
        }

        lock.lock()
        initializedStateDirectory = stateDirectory
        lock.unlock()
    }

    func meshCall(requestJSON: String) -> String {
        consumeCString {
            requestJSON.withCString { SMMobile_MeshCall($0) }
        }
    }

    func respondPrompt(promptID: String, approved: Bool) -> Bool {
        promptID.withCString { SMMobile_RespondPrompt($0, approved ? 1 : 0) } != 0
    }

    func startCollector(requestJSON: String) -> Int64 {
        requestJSON.withCString { SMMobile_StartCollector($0) }
    }

    func pollCollector(handle: Int64, timeoutMs: Int32) -> String {
        consumeCString {
            SMMobile_PollCollector(handle, timeoutMs)
        }
    }

    func setCollectorDetail(handle: Int64, detailActive: Bool) -> Bool {
        SMMobile_SetCollectorDetail(handle, detailActive ? 1 : 0) != 0
    }

    func stopCollector(handle: Int64) {
        SMMobile_StopCollector(handle)
    }

    func execScript(requestJSON: String) -> String {
        consumeCString {
            requestJSON.withCString { SMMobile_ExecScript($0) }
        }
    }

    func openTerminal(requestJSON: String) -> Int64 {
        requestJSON.withCString { SMMobile_OpenTerminal($0) }
    }

    func readTerminal(handle: Int64, timeoutMs: Int32) -> InProcessTerminalReadEvent {
        var outBytes: UnsafeMutablePointer<UInt8>?
        var outLen: Int32 = 0
        var outMeta: UnsafeMutablePointer<CChar>?

        let kind = SMMobile_ReadTerminal(handle, timeoutMs, &outBytes, &outLen, &outMeta)
        defer {
            if let outBytes {
                SMMobile_FreeBytes(UnsafeMutableRawPointer(outBytes))
            }
            if let outMeta {
                SMMobile_FreeString(outMeta)
            }
        }

        switch kind {
        case 1:
            if let outBytes, outLen > 0 {
                return .data(Array(UnsafeBufferPointer(start: outBytes, count: Int(outLen))))
            }
            return .timeout
        case 2:
            if let outMeta {
                return .metaJSON(String(cString: outMeta))
            }
            return .timeout
        default:
            return .timeout
        }
    }

    func writeTerminal(handle: Int64, data: [UInt8]) -> Int32 {
        guard !data.isEmpty else { return 0 }
        return data.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return 0 }
            return SMMobile_WriteTerminal(handle, base, Int32(buffer.count))
        }
    }

    func resizeTerminal(handle: Int64, cols: Int32, rows: Int32) -> Int32 {
        SMMobile_ResizeTerminal(handle, cols, rows)
    }

    func closeTerminal(handle: Int64) {
        SMMobile_CloseTerminal(handle)
    }

    func openSFTPFD(requestJSON: String) throws -> Int32 {
        var errPtr: UnsafeMutablePointer<CChar>?
        let fd = requestJSON.withCString { SMMobile_OpenSFTPFD($0, &errPtr) }
        defer {
            if let errPtr {
                SMMobile_FreeString(errPtr)
            }
        }
        if fd >= 0 {
            return fd
        }
        var message = "打开进程内 SFTP 通道失败。"
        if let errPtr {
            let raw = String(cString: errPtr)
            struct ErrorPayload: Decodable { var error: String? }
            if let decoded = try? JSONDecoder().decode(ErrorPayload.self, from: Data(raw.utf8)),
               let err = decoded.error, !err.isEmpty {
                message = err
            } else if !raw.isEmpty {
                message = raw
            }
        }
        throw InProcessSSHError.bridgeError(message)
    }

    // MARK: - Helpers

    private func consumeCString(_ call: () -> UnsafeMutablePointer<CChar>?) -> String {
        guard let ptr = call() else {
            return #"{"ok":false,"error":"bridge returned null"}"#
        }
        defer { SMMobile_FreeString(ptr) }
        return String(cString: ptr)
    }
}
