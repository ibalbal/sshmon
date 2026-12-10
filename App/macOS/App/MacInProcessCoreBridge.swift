import Foundation
import SSHMonCore
import SSHMonMobileCore
import SSHMonShared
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
        return appSupport
            .appendingPathComponent(BrandConstants.appSupportDirName, isDirectory: true)
            .appendingPathComponent("mesh-inproc", isDirectory: true)
    }

    static func defaultDirectClientSSHStateDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent(BrandConstants.appSupportDirName, isDirectory: true)
            .appendingPathComponent("ssh-inproc", isDirectory: true)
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

    // P1-03 removed the old SSH C exports. Existing nonterminal Swift
    // callers receive an unavailable result until their 5c migration.
    func respondPrompt(promptID: String, approved: Bool) -> Bool { false }

    func startCollector(requestJSON: String) -> Int64 { -1 }

    func pollCollector(handle: Int64, timeoutMs: Int32) -> String {
        Self.unavailableSSHResponse
    }

    func setCollectorDetail(handle: Int64, detailActive: Bool) -> Bool { false }

    func stopCollector(handle: Int64) {}

    func execScript(requestJSON: String) -> String { Self.unavailableSSHResponse }

    func openSFTPFD(requestJSON: String) throws -> Int32 {
        throw InProcessSSHError.backendUnavailable
    }

    private static let unavailableSSHResponse =
        #"{"ok":false,"state":"error","error":"内建进程内 SSH 引擎尚未初始化。"}"#

    // MARK: - Helpers

    private func consumeCString(_ call: () -> UnsafeMutablePointer<CChar>?) -> String {
        guard let ptr = call() else {
            return #"{"ok":false,"error":"bridge returned null"}"#
        }
        defer { SMMobile_FreeString(ptr) }
        return String(cString: ptr)
    }
}
