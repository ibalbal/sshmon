import Foundation

enum ObservationMigrationSwitch {
    static let defaultsKey = "debug.observable.v1"

    static var isFineGrainedEnabled: Bool {
        if let value = UserDefaults.standard.object(forKey: defaultsKey) as? Bool {
            return value
        }
        return true
    }
}
