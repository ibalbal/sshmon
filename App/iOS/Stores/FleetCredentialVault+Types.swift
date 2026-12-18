import Foundation
import SSHMonCore

extension FleetCredentialVault {
    public enum Step: String, Sendable, CaseIterable {
        case fieldWritten, materialsVerified, beforeManifestCommit, manifestCommitted, beforeGC
    }

    /// Thrown by a fault hook to model a process crash at a boundary: no cleanup runs (unlike ordinary errors).
    public struct SimulatedCrash: Error {
        public init() {}
    }

    public enum Failure: Error, LocalizedError, Equatable {
        case publicKeyUnavailable

        public var errorDescription: String? {
            switch self {
            case .publicKeyUnavailable:
                String(localized: "无法从私钥解析公钥，请确认私钥口令正确或重新导入 OpenSSH 格式私钥。")
            }
        }
    }

    /// Why the configuration cannot be trusted. Each keeps the previously trusted state and blocks commit and GC.
    public enum Block: Equatable, Sendable {
        /// The manifest or a pre-revision file exists but cannot be read now (device locked, permission, I/O).
        case unreadable(String)
        /// The manifest or a pre-revision file cannot be decoded.
        case corrupt
        /// The manifest belongs to another account scope.
        case scopeMismatch
        /// The manifest decodes but its version or reference structure is incomplete.
        case incomplete(String)
        /// This vault loaded or made a commit and the committed manifest is gone.
        case vanished
    }

    public enum LoadState: Equatable, Sendable {
        case committed
        case firstInitialization
        case legacy
        case blocked(Block)
    }

    public enum Operation: Sendable {
        case publish, commit, collectGarbage
    }

    public enum Refusal: Error, LocalizedError, Equatable {
        case blocked(Block)
        /// GC before the first trusted commit of a first initialization.
        case noTrustedCommit
        /// GC on an unmigrated pre-revision configuration: no material's ownership is confirmed yet.
        case legacyUnconfirmed
        /// Another write holds the coordination; the lazy GC runs again after the next commit or start.
        case writeInProgress
        /// The committed manifest is no longer the version this vault holds (another writer committed).
        case stale
        /// The commit would publish a manifest that fails its own trust check.
        case invalidConfiguration(String)
        /// The editor could not read the saved material when it opened: saving would overwrite it blindly.
        case editBasisUnreadable
        /// The record's saved material changed after the editor opened (another save, a late "remember password").
        case editBasisChanged

        public var errorDescription: String? {
            switch self {
            case .blocked(.unreadable):
                String(localized: "主机配置暂不可读（设备可能尚未解锁），已暂停保存与清理，请解锁后重试。")
            case .blocked(.corrupt):
                String(localized: "主机配置文件已损坏，无法读取；已暂停保存与清理，现有凭据不会被删除。")
            case .blocked(.scopeMismatch):
                String(localized: "主机配置属于其他账号，已暂停保存与清理。")
            case .blocked(.incomplete):
                String(localized: "主机配置引用不完整，已暂停保存与清理，现有凭据不会被删除。")
            case .blocked(.vanished):
                String(localized: "主机配置文件在运行中消失，已暂停保存与清理，请重新启动应用。")
            case .noTrustedCommit, .legacyUnconfirmed, .writeInProgress:
                String(localized: "暂不清理凭据。")
            case .stale:
                String(localized: "配置已被其他操作更新，本次保存已取消，请重试。")
            case .invalidConfiguration:
                String(localized: "配置引用不完整，本次保存已取消。")
            case .editBasisUnreadable:
                String(localized: "无法读取已保存的凭据（设备可能尚未解锁），为避免覆盖已阻止保存。请解锁后重新打开此页。")
            case .editBasisChanged:
                String(localized: "此记录的凭据已在别处更新，本次保存已取消。请关闭后重新打开此页再编辑。")
            }
        }
    }
}
