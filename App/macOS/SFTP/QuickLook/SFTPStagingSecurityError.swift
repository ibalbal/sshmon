import Foundation

enum SFTPStagingSecurityError: LocalizedError, Equatable {
    case insecureStagingDirectory(String)
    case insecureStagedFile(String)
    case fileTooLargeForQuickLook(UInt64)
    case fileTooLargeForExternalEdit(UInt64)
    case unsupportedEntryKind

    var errorDescription: String? {
        switch self {
        case .insecureStagingDirectory(let reason):
            return "本地安全暂存目录校验失败：\(reason)"
        case .insecureStagedFile(let reason):
            return "本地暂存文件安全校验失败：\(reason)"
        case .fileTooLargeForQuickLook:
            return SFTPQuickLookController.fileTooLargeMessage
        case .fileTooLargeForExternalEdit:
            return SFTPExternalEditManager.fileTooLargeMessage
        case .unsupportedEntryKind:
            return "仅支持对普通文件执行此操作。"
        }
    }
}
