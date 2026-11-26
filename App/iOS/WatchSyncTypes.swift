import Foundation
import SSHMonShared

public enum WatchPushOutcome: Equatable, Sendable {
    case deliveredRealtime(hostCount: Int)
    case queuedBackground(hostCount: Int)
    case pendingActivation(hostCount: Int)
    case notConfiguredOnPhone(String)
    case failed(String)
}

public struct WatchPullResponseData: Sendable {
    public var serverURL: String
    public var watchToken: String
    public var catalog: WatchCatalog
    public var authState: WatchPhoneAuthState

    public init(serverURL: String, watchToken: String, catalog: WatchCatalog, authState: WatchPhoneAuthState) {
        self.serverURL = serverURL
        self.watchToken = watchToken
        self.catalog = catalog
        self.authState = authState
    }
}
