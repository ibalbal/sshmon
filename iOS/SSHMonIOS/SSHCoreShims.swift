import Foundation

/// Pure-Foundation sanitizer and argument validator allowing SSHMonIOS to share
/// pure model & SM2 metrics decoder sources from `Sources/SSHMonCore` without Foundation.Process.
public enum SSHOutputSanitizer {
    private static let ansiRegex = try! NSRegularExpression(pattern: "\u{001B}\\[[0-?]*[ -/]*[@-~]")

    public static func clean(_ input: String) -> String {
        if input.utf8.allSatisfy({ ($0 >= 0x20 && $0 != 0x7F) || $0 == 0x0A || $0 == 0x09 }) {
            return input
        }
        let stripped: String
        if input.utf8.contains(0x1B) {
            let range = NSRange(input.startIndex..., in: input)
            stripped = ansiRegex.stringByReplacingMatches(in: input, range: range, withTemplate: "")
        } else {
            stripped = input
        }
        return String(String.UnicodeScalarView(stripped.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        }))
    }
}

enum SSHArguments {
    static func validate(_ value: SSHConnectionConfiguration) throws {
        if value.jumpChannelID != nil && value.peerNodeID != nil {
            throw SSHError.invalidConfiguration("不能同时绑定 SSH 跳板通道与组网设备通道。")
        }
        guard !value.host.isEmpty,
              value.host.utf8.count <= 253,
              !value.host.hasPrefix("-"),
              !value.host.contains(where: { $0.isWhitespace || $0.isNewline }),
              value.host.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw SSHError.invalidConfiguration("请输入有效的服务器地址。")
        }
        if let username = value.username, !username.isEmpty {
            guard !username.hasPrefix("-"), username.utf8.count <= 128 else {
                throw SSHError.invalidConfiguration("SSH 用户名格式无效。")
            }
        }
        if let port = value.port, !(1...65535).contains(port) {
            throw SSHError.invalidConfiguration("端口范围为 1–65535。")
        }
        guard (5...300).contains(value.connectionTimeoutSeconds) else {
            throw SSHError.invalidConfiguration("SSH 超时应为 5–300 秒。")
        }
    }
}
