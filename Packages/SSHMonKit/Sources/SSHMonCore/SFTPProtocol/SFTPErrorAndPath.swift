import Foundation

public enum SFTPError: Error, LocalizedError, Equatable, Sendable {
    case disconnected
    case protocolViolation(String)
    case remoteStatus(code: UInt32, message: String)
    case localFileError(String)
    case invalidFileName(String)
    case unsupportedPeerDirect
    case localMeshDaemonOutdated
    case peerDirectFailed(String)
    case fileTooLargeForEditor(UInt64)
    case binaryFileNotEditable
    case cancelled

    public static let statusOK: UInt32 = 0
    public static let statusEOF: UInt32 = 1
    public static let statusNoSuchFile: UInt32 = 2
    public static let statusPermissionDenied: UInt32 = 3
    public static let statusFailure: UInt32 = 4

    public var errorDescription: String? {
        switch self {
        case .disconnected:
            return "SFTP 连接已断开。"
        case .protocolViolation(let detail):
            return "SFTP 协议解析异常：\(detail)"
        case .remoteStatus(let code, let message):
            let trimmed = SSHOutputSanitizer.clean(message).trimmingCharacters(in: .whitespacesAndNewlines)
            switch code {
            case Self.statusNoSuchFile:
                return "远端路径或文件不存在。"
            case Self.statusPermissionDenied:
                return "权限不足，服务器拒绝了此文件操作。"
            default:
                return trimmed.isEmpty ? "远端文件操作失败（状态码 \(code)）。" : "远端文件操作失败：\(trimmed)"
            }
        case .localFileError(let detail):
            return "本地文件读写失败：\(detail)"
        case .invalidFileName(let reason):
            return reason
        case .unsupportedPeerDirect:
            return "当前节点暂不支持 SFTP 文件通道。"
        case .localMeshDaemonOutdated:
            return "本地组网守护进程版本较旧（缺少 SFTP 桥接接口），请重启 SSH Mon 自动升级组件后再试。"
        case .peerDirectFailed(let detail):
            return detail
        case .fileTooLargeForEditor(let limit):
            return "文件超过在线快速编辑上限（\(limit / 1024) KiB），请下载到本地编辑。"
        case .binaryFileNotEditable:
            return "该文件为二进制或非 UTF-8 文本格式，暂不支持在线文本编辑，请直接下载查看。"
        case .cancelled:
            return "传输已取消。"
        }
    }
}

public enum SFTPPath {
    private static func normalizeWindowsDriveInput(_ trimmed: String) -> String {
        let bytes = Array(trimmed.utf8)
        if bytes.count >= 2,
           ((bytes[0] >= 65 && bytes[0] <= 90) || (bytes[0] >= 97 && bytes[0] <= 122)),
           bytes[1] == 58,
           (bytes.count == 2 || bytes[2] == 47 || bytes[2] == 92) {
            return "/" + trimmed.replacingOccurrences(of: "\\", with: "/")
        }
        if bytes.count >= 3,
           bytes[0] == 47,
           ((bytes[1] >= 65 && bytes[1] <= 90) || (bytes[1] >= 97 && bytes[1] <= 122)),
           bytes[2] == 58 {
            return trimmed.replacingOccurrences(of: "\\", with: "/")
        }
        return trimmed
    }

    public static func normalize(_ raw: String) -> String {
        let trimmed = normalizeWindowsDriveInput(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !trimmed.isEmpty else { return "/" }
        guard trimmed.hasPrefix("/") else { return trimmed }
        var parts: [String] = []
        for component in trimmed.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else {
                parts.append(String(component))
            }
        }
        return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
    }

    public static func join(_ directory: String, _ name: String) -> String {
        let base = normalize(directory)
        let cleanName = name.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanName.isEmpty else { return base }
        return base == "/" ? "/\(cleanName)" : "\(base)/\(cleanName)"
    }

    public static func parent(of path: String) -> String {
        let norm = normalize(path)
        guard norm != "/", norm.hasPrefix("/") else { return "/" }
        guard let slash = norm.lastIndex(of: "/"), slash != norm.startIndex else { return "/" }
        return String(norm[..<slash])
    }

    public static func breadcrumbs(for path: String) -> [(title: String, path: String)] {
        let norm = normalize(path)
        var crumbs: [(title: String, path: String)] = [("/", "/")]
        guard norm != "/" else { return crumbs }
        var running = ""
        for part in norm.split(separator: "/", omittingEmptySubsequences: true) {
            let segment = String(part)
            running += "/\(segment)"
            crumbs.append((segment, running))
        }
        return crumbs
    }

    public static func validateSingleName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SFTPError.invalidFileName("请输入文件或文件夹名称。")
        }
        guard trimmed != "." && trimmed != ".." else {
            throw SFTPError.invalidFileName("名称不能为「.」或「..」。")
        }
        guard !trimmed.contains("/"), !trimmed.contains("\0") else {
            throw SFTPError.invalidFileName("名称不能包含斜杠「/」或空字符。")
        }
        guard trimmed.utf8.count <= 255 else {
            throw SFTPError.invalidFileName("名称长度不能超过 255 字节。")
        }
        return trimmed
    }
}
