import Foundation

/// Widget freshness and selection are independent of the network request clock.
public enum WatchDisplayPolicy {
    public static let maximumAge: TimeInterval = 1_200
    public static let refreshInterval: TimeInterval = 900

    public static func fleet(_ hosts: [HostSnapshot], preferredID: UUID? = nil) -> [HostSnapshot] {
        Array(hosts.sorted {
            if ($0.hostID == preferredID) != ($1.hostID == preferredID) { return $0.hostID == preferredID }
            let comparison = $0.name.localizedStandardCompare($1.name)
            return comparison == .orderedSame ? $0.hostID.uuidString < $1.hostID.uuidString : comparison == .orderedAscending
        }.prefix(3))
    }

    public static func attentionHost(_ hosts: [HostSnapshot], at date: Date) -> HostSnapshot? {
        hosts.sorted {
            let a = severity($0, at: date), b = severity($1, at: date)
            return a == b ? $0.hostID.uuidString < $1.hostID.uuidString : a > b
        }.first
    }

    private static func severity(_ host: HostSnapshot, at date: Date) -> Double {
        // Loss of visibility outranks a healthy host's last resource readings.
        if host.isStale(at: date, maximumAge: maximumAge) { return 200 }
        return [host.cpuPercent, host.memoryPercent, host.diskPercent].compactMap { $0 }.max() ?? -1
    }

    public static func expiryDates(_ hosts: [HostSnapshot], after now: Date) -> [Date] {
        Array(Set(hosts.compactMap { host -> Date? in
            guard !host.isStale(at: now, maximumAge: maximumAge), let sampledAt = host.sampledAt else { return nil }
            return sampledAt.addingTimeInterval(maximumAge + 1)
        })).sorted()
    }
}
