import SSHMonShared
import Foundation

enum ObservationMigrationSwitch {
    static let defaultsKey = "debug.observable.v1"

    static func isFineGrainedEnabled(in defaults: AirTTYPreferences) -> Bool {
        if let value = defaults.object(forKey: defaultsKey) as? Bool {
            return value
        }
        return true
    }
}
