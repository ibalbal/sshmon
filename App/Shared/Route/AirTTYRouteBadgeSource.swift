import Foundation
import SSHMonCore

/// Session identity is supplied by the owner of the row. No endpoint or configuration
/// fields are used to classify the path.
struct AirTTYRouteBadgeSource: Equatable, Sendable {
    let route: AirTTYRoute?
    let state: AirTTYRouteBadgeState
    private(set) var reconnectingSince: Date?

    static func session(_ snapshot: AirTTYSessionSnapshot?, reconnectingSince: Date? = nil) -> Self {
        switch snapshot?.state.phase {
        case .closed, .failed:
            return .init(route: nil, state: .disconnected)
        case .reconnecting:
            return .init(route: nil, state: .reconnecting(waitedSeconds: 0),
                         reconnectingSince: reconnectingSince ?? snapshot?.reconnectingSince)
        default:
            if let reconnectingSince {
                return .init(route: nil, state: .reconnecting(waitedSeconds: 0), reconnectingSince: reconnectingSince)
            }
            return .init(route: snapshot?.route, state: .observing)
        }
    }

    /// A nil entry represents an open session whose first event is still pending.
    static func host(
        sessions: [AirTTYSessionSnapshot?], isMesh: Bool, peerRoute: AirTTYRoute?
    ) -> Self {
        let active = sessions.filter { $0?.state.phase != .closed && $0?.state.phase != .failed }
        if !active.isEmpty {
            let latest = active.compactMap { $0 }.max { $0.routeSequence < $1.routeSequence }
            return .session(latest)
        }
        guard isMesh else { return .init(route: nil, state: .hidden) }
        return .init(route: peerRoute, state: peerRoute == nil ? .disconnected : .observing)
    }

    func summary(languageCode: String) -> String? {
        switch state {
        case .hidden: return nil
        case .disconnected: return AirTTYRouteL10n.disconnected(languageCode: languageCode)
        case .reconnecting: return AirTTYRouteL10n.reconnecting(languageCode: languageCode)
        case .observing:
            guard let route else { return AirTTYRouteL10n.waitingForRoute(languageCode: languageCode) }
            let name = route.displayName(languageCode: languageCode)
            guard route.kind != .local, route.hasKnownRTT else { return name }
            return "\(name) · \(route.rttMs) ms"
        }
    }
}

extension RouteBadgeView {
    init(source: AirTTYRouteBadgeSource, destination: String?, reconnect: (() -> Void)? = nil) {
        self.init(route: source.route, state: source.state, detailContext: .init(destination: destination),
                  reconnect: reconnect, reconnectingSince: source.reconnectingSince)
    }
}
