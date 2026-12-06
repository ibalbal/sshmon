import Foundation

enum SettingsResourceTarget: Equatable {
    case server(UUID)
    case identity(UUID)
    case channel(UUID)

    var route: SettingsRoute {
        switch self {
        case .server: .connection
        case .identity: .identities
        case .channel: .channels
        }
    }
}

extension AppModel {
    func showSettingsResource(_ target: SettingsResourceTarget) {
        settingsResourceTarget = target
        settingsRoute = target.route
    }
}
