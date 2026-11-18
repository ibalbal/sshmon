import Foundation

enum SSHAppSupport {
    static func helperURL() -> URL? {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ServerMonitorAskpass")
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        let adjacent = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("ServerMonitorAskpass")
        return FileManager.default.isExecutableFile(atPath: adjacent.path) ? adjacent : nil
    }
}
