import Foundation
import SwiftUI
import WidgetKit
import ServerMonitorShared

@MainActor
final class WatchModel: ObservableObject {
    @Published private(set) var hosts: [HostSnapshot] = []
    @Published private(set) var isLoading = false
    @Published private(set) var message = ""
    @Published private(set) var isDemo = false
    @Published private(set) var source: WatchSource = .mac
    @Published private(set) var address = ""
    @Published private(set) var lastReceived: Date?
    private var generation = UUID()
    private var lastWidgetReload = Date.distantPast
    init() {
        source = WatchConnection.defaults.string(forKey: "watch.source.v1").flatMap(WatchSource.init(rawValue:)) ?? .mac
        address = source.savedAddress
        if !address.isEmpty, let catalog = WatchConnection.cached(source) {
            hosts = catalog.hosts
            message = "上次快照 · 等待刷新"
        }
        if ProcessInfo.processInfo.arguments.contains("--demo") { showDemo() }
    }

    var configured: Bool { !address.isEmpty }
    func activate(_ source: WatchSource) {
        generation = UUID(); self.source = source; address = source.savedAddress
        WatchConnection.defaults.set(source.rawValue, forKey: "watch.source.v1")
        isDemo = false; isLoading = false; lastReceived = nil
        hosts = WatchConnection.cached(source)?.hosts ?? []
        message = hosts.isEmpty ? "" : "上次快照 · 等待刷新"
    }
    func selectWidgetHost(_ id: UUID) {
        guard !isDemo else { return }
        WatchConnection.defaults.set(id.uuidString, forKey: "watch.\(source.rawValue).selected-host.v1")
        WidgetCenter.shared.reloadAllTimelines()
    }
    func isWidgetHost(_ id: UUID) -> Bool {
        WatchConnection.defaults.string(forKey: "watch.\(source.rawValue).selected-host.v1") == id.uuidString
    }
    var refreshFailed: Bool { !message.isEmpty && !isDemo }
    var orderedHosts: [HostSnapshot] {
        hosts.sorted { a, b in
            if needsAttention(a) != needsAttention(b) { return needsAttention(a) }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
    func needsAttention(_ host: HostSnapshot) -> Bool {
        host.isStale() || [host.cpuPercent, host.memoryPercent, host.diskPercent].contains { ($0 ?? 0) >= 90 }
    }

    func configure(source: WatchSource, address input: String, token: String) throws {
        let endpoint = try WatchEndpoint.url(from: input)
        guard source == .mac || endpoint.scheme == "https" else { throw SetupError.https }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (32...128).contains(trimmed.utf8.count), trimmed.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw SetupError.token
        }
        try WatchCredential.save(trimmed, source: source)
        generation = UUID()
        self.source = source
        address = endpoint.deletingLastPathComponent().deletingLastPathComponent().absoluteString
        WatchConnection.defaults.set(address, forKey: "watch.\(source.rawValue).address.v1")
        WatchConnection.defaults.set(source.rawValue, forKey: "watch.source.v1")
        isDemo = false; hosts = []; lastReceived = nil; message = ""; isLoading = false
        WatchConnection.clear(source)
        WidgetCenter.shared.reloadAllTimelines()
    }

    func disconnect() throws {
        try WatchCredential.delete(source)
        generation = UUID()
        address = ""; hosts = []; message = ""; isDemo = false; isLoading = false; lastReceived = nil
        WatchConnection.defaults.removeObject(forKey: "watch.\(source.rawValue).address.v1")
        WatchConnection.clear(source)
        WidgetCenter.shared.reloadAllTimelines()
    }

    func showDemo() {
        generation = UUID(); isLoading = false; isDemo = true; message = ""; lastReceived = nil
        let now = Date()
        hosts = ["production-01", "mysql-01", "worker-01", "staging"].enumerated().map { index, name in
            let cpu = [23.4, 12.8, 94.1, 0][index], memory = [62.1, 78.6, 42.3, 0][index]
            let sampledAt = index == 3 ? now.addingTimeInterval(-300) : now
            let curve = (0..<30).map { point in
                SnapshotPoint(sampledAt: sampledAt.addingTimeInterval(Double(point - 29) * 2),
                    value: min(100, max(0, cpu + sin(Double(point) * 0.6) * 7)))
            }
            return HostSnapshot(hostID: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!,
                name: name, status: index == 3 ? .disconnected : .connected, sampledAt: sampledAt,
                cpuPercent: index == 3 ? nil : cpu, memoryPercent: index == 3 ? nil : memory,
                temperatureCelsius: index == 0 ? 52 : nil, receiveBytesPerSecond: index == 3 ? nil : 2_400_000,
                sendBytesPerSecond: index == 3 ? nil : 186_000, diskPercent: index == 3 ? nil : 48.2,
                cpuHistory: index == 3 ? [] : curve)
        }
    }
    func endDemo() { generation = UUID(); isDemo = false; hosts = []; message = "" }

    func refresh() async {
        guard configured, !isDemo, !isLoading else { return }
        isLoading = true
        let revision = generation
        defer { if generation == revision { isLoading = false } }
        do {
            let catalog = try await WatchFetcher.fetch(address: address, token: WatchCredential.read(source))
            try Task.checkCancellation()
            guard generation == revision else { return }
            hosts = catalog.hosts; lastReceived = Date(); message = ""
            WatchConnection.save(catalog, source: source)
            if Date().timeIntervalSince(lastWidgetReload) > 300 {
                lastWidgetReload = Date()
                WidgetCenter.shared.reloadAllTimelines()
            }
        } catch {
            guard generation == revision, !Task.isCancelled else { return }
            message = (error as? WatchTransportError)?.localizedDescription ?? (source == .mac
                ? "连接失败，请确认 Mac 在线、已开启共享，且与手表处于同一局域网。"
                : "连接失败，请确认服务器采集服务与 HTTPS 地址可访问。")
        }
    }

    enum SetupError: Error, LocalizedError {
        case token, https
        var errorDescription: String? {
            self == .token ? "请完整输入访问令牌（至少 32 个字符）。" : "服务器直连需要使用受信任的 HTTPS 地址。"
        }
    }
}
