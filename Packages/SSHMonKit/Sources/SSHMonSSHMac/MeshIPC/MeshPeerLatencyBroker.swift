#if os(macOS)
import Foundation
import SSHMonCore

public struct MeshPeerLatencySample: Equatable, Sendable {
    public var rttMillis: Int?
    public var linkType: MeshLinkType?

    public init(rttMillis: Int? = nil, linkType: MeshLinkType? = nil) {
        self.rttMillis = rttMillis
        self.linkType = linkType
    }
}

/// Coalesces Mesh `/v1/status` snapshots and `/v1/peers/ping` probes across all open macOS
/// terminal tabs and split panes so multiple sessions to the same peer share one lightweight
/// measurement path instead of opening redundant `PING_DIAG` QUIC streams every few seconds.
public actor MeshPeerLatencyBroker {
    public static let shared = MeshPeerLatencyBroker()

    private struct CachedStatus {
        let status: MeshDaemonStatus
        let fetchedAt: ContinuousClock.Instant
    }

    private struct CachedProbe {
        let sample: MeshPeerLatencySample
        let probedAt: ContinuousClock.Instant
    }

    private let statusTTL: Duration
    private let probeTTL: Duration
    private let freshRTTMaxAgeMs: Int64
    private let nowProvider: @Sendable () -> ContinuousClock.Instant
    private let epochMsProvider: @Sendable () -> Int64

    private var cachedStatuses: [String: CachedStatus] = [:]
    private var inFlightStatuses: [String: Task<MeshDaemonStatus?, Never>] = [:]
    private var cachedProbes: [String: CachedProbe] = [:]
    private var inFlightProbes: [String: Task<MeshPeerLatencySample?, Never>] = [:]

    public init(
        statusTTL: Duration = .seconds(3),
        probeTTL: Duration = .seconds(10),
        freshRTTMaxAgeMs: Int64 = 15_000,
        nowProvider: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        epochMsProvider: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) }
    ) {
        self.statusTTL = statusTTL
        self.probeTTL = probeTTL
        self.freshRTTMaxAgeMs = max(1_000, freshRTTMaxAgeMs)
        self.nowProvider = nowProvider
        self.epochMsProvider = epochMsProvider
    }

    /// Resolves peer `linkType` and `rttMillis` using passive `/v1/status` first (zero QUIC
    /// streams when Disco/QUIC keepalive keeps `rttUpdatedAt` fresh), falling back to a single
    /// deduplicated `pingPeer(preferCached: true)` probe when `allowActiveProbe` is true and
    /// cached RTT is absent or stale.
    public func sample(
        peerNodeID: String,
        endpointKey: String,
        allowActiveProbe: Bool,
        fetchStatus: @escaping @Sendable () async -> MeshDaemonStatus?,
        pingPeer: @escaping @Sendable (_ preferCached: Bool, _ maxAgeMs: Int64) async -> MeshPeerRuntimeStatus?
    ) async -> MeshPeerLatencySample? {
        let peerKey = "\(endpointKey)|\(peerNodeID)"
        let statusPeer = await fetchCachedStatus(endpointKey: endpointKey, fetchStatus: fetchStatus)?
            .peers
            .first(where: { $0.node.id == peerNodeID })

        if let statusPeer {
            let statusSample = MeshPeerLatencySample(
                rttMillis: statusPeer.rttMillis > 0 ? Int(statusPeer.rttMillis) : nil,
                linkType: statusPeer.linkType
            )
            if !allowActiveProbe {
                return statusSample
            }
            if statusPeer.linkType != .disconnected,
               statusPeer.rttMillis > 0,
               isFresh(updatedAtMs: statusPeer.rttUpdatedAt) {
                cachedProbes[peerKey] = CachedProbe(sample: statusSample, probedAt: nowProvider())
                return statusSample
            }
        } else if !allowActiveProbe {
            return nil
        }

        let now = nowProvider()
        if let cached = cachedProbes[peerKey], (now - cached.probedAt) < probeTTL {
            var merged = cached.sample
            if let statusLink = statusPeer?.linkType, statusLink != .disconnected {
                merged.linkType = statusLink
            }
            return merged
        }

        let maxAge = freshRTTMaxAgeMs
        let probeTask: Task<MeshPeerLatencySample?, Never>
        if let existing = inFlightProbes[peerKey] {
            probeTask = existing
        } else {
            let created = Task<MeshPeerLatencySample?, Never> {
                guard let runtime = await pingPeer(true, maxAge) else { return nil }
                return MeshPeerLatencySample(
                    rttMillis: runtime.rttMillis > 0 ? Int(runtime.rttMillis) : nil,
                    linkType: runtime.linkType
                )
            }
            inFlightProbes[peerKey] = created
            probeTask = created
        }

        let probed = await probeTask.value
        if inFlightProbes[peerKey] == probeTask {
            inFlightProbes.removeValue(forKey: peerKey)
        }
        if let probed {
            cachedProbes[peerKey] = CachedProbe(sample: probed, probedAt: nowProvider())
            return probed
        }

        if let statusPeer {
            return MeshPeerLatencySample(
                rttMillis: statusPeer.rttMillis > 0 ? Int(statusPeer.rttMillis) : nil,
                linkType: statusPeer.linkType
            )
        }
        return nil
    }

    public func clearCache() {
        cachedStatuses.removeAll()
        cachedProbes.removeAll()
    }

    private func fetchCachedStatus(
        endpointKey: String,
        fetchStatus: @escaping @Sendable () async -> MeshDaemonStatus?
    ) async -> MeshDaemonStatus? {
        let now = nowProvider()
        if let cached = cachedStatuses[endpointKey], (now - cached.fetchedAt) < statusTTL {
            return cached.status
        }
        let task: Task<MeshDaemonStatus?, Never>
        if let existing = inFlightStatuses[endpointKey] {
            task = existing
        } else {
            let created = Task<MeshDaemonStatus?, Never> {
                await fetchStatus()
            }
            inFlightStatuses[endpointKey] = created
            task = created
        }
        let result = await task.value
        if inFlightStatuses[endpointKey] == task {
            inFlightStatuses.removeValue(forKey: endpointKey)
        }
        if let result {
            cachedStatuses[endpointKey] = CachedStatus(status: result, fetchedAt: nowProvider())
        }
        return result
    }

    private func isFresh(updatedAtMs: Int64?) -> Bool {
        guard let updatedAtMs, updatedAtMs > 0 else { return false }
        let ageMs = epochMsProvider() - updatedAtMs
        return ageMs >= -5_000 && ageMs <= freshRTTMaxAgeMs
    }
}
#endif
