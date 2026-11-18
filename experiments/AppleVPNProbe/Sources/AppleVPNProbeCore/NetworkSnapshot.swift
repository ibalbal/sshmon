import Foundation
import CryptoKit
import Darwin

public struct NetworkSnapshot: Sendable {
    public let externalVPNs: [String: String]?
    public let defaultRoute: String?
    public let dnsFingerprint: String?
    public var canCompare: Bool { externalVPNs != nil && defaultRoute != nil && dnsFingerprint != nil }
    public var connectedExternalCount: Int { externalVPNs?.values.filter { $0 == "Connected" }.count ?? 0 }

    public static func capture() -> Self {
        let vpn = command("/usr/sbin/scutil", ["--nc", "list"]).map(parseServices)
        let route = command("/sbin/route", ["-n", "get", "default"]).map(parseRoute)
        let dns = command("/usr/sbin/scutil", ["--dns"]).map {
            SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        return Self(externalVPNs: vpn, defaultRoute: route?.isEmpty == false ? route : nil, dnsFingerprint: dns)
    }

    public func changes(comparedTo previous: Self) -> [String] {
        guard canCompare, previous.canCompare else { return ["未取得完整网络基线，无法判断并行隔离"] }
        var values: [String] = []
        if defaultRoute != previous.defaultRoute { values.append("系统 IPv4 默认路由变化") }
        if dnsFingerprint != previous.dnsFingerprint { values.append("系统 DNS 状态变化") }
        for (service, status) in previous.externalVPNs ?? [:] where status == "Connected" {
            if externalVPNs?[service] != status { values.append("原有 VPN 连接状态变化") }
        }
        return values
    }

    /// DNS resolver additions can be scoped to the new VPN. Record them, but
    /// do not equate every DNS change with proof that another VPN broke.
    public func requiresStoppingProbe(comparedTo previous: Self, stopOnDefaultRouteChange: Bool = true) -> Bool {
        guard canCompare, previous.canCompare else { return true }
        if stopOnDefaultRouteChange && defaultRoute != previous.defaultRoute { return true }
        for (service, status) in previous.externalVPNs ?? [:] where status == "Connected" {
            if externalVPNs?[service] != status { return true }
        }
        return false
    }

    public static func parseServices(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        let pattern = #"\(([^)]+)\)\s+([0-9A-Fa-f-]{36})\s+.*\"([^\"]+)\""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return result }
        for line in text.split(separator: "\n") {
            let string = String(line)
            guard let match = regex.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)),
                  let state = Range(match.range(at: 1), in: string), let id = Range(match.range(at: 2), in: string),
                  let name = Range(match.range(at: 3), in: string), string[name] != AppleVPNClient.configurationName else { continue }
            result[String(string[id])] = String(string[state])
        }
        return result
    }

    public static func parseRoute(_ text: String) -> String {
        text.split(separator: "\n").compactMap { line -> String? in
            let value = line.trimmingCharacters(in: .whitespaces)
            return value.hasPrefix("gateway:") || value.hasPrefix("interface:") ? value : nil
        }.sorted().joined(separator: "\n")
    }

    private static func command(_ path: String, _ arguments: [String]) -> String? {
        let task = Process(); let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: path); task.arguments = arguments
        task.standardOutput = pipe; task.standardError = FileHandle.nullDevice; task.standardInput = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(3)
        while task.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if task.isRunning { task.terminate(); Thread.sleep(forTimeInterval: 0.05); if task.isRunning { _ = kill(task.processIdentifier, SIGKILL) } }
        task.waitUntilExit()
        guard task.terminationStatus == 0, let data = try? pipe.fileHandleForReading.readToEnd(), data.count < 131_072 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
