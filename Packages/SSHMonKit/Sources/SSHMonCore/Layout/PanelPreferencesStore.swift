import SSHMonShared
import Foundation

/// Defaults are a reusable appearance template. Window frames remain host-owned.
@MainActor
public final class PanelPreferencesStore {
    public private(set) var defaultPreferences: PanelPreferences
    private let defaults: AirTTYPreferences?
    private var overrides: [UUID: PanelPreferences] = [:]
    private var registered: Set<UUID> = []
    private static let defaultKey = "panel.defaults.v1"

    /// A nil defaults store keeps demonstration changes entirely in memory.
    public init(defaults: AirTTYPreferences?) {
        self.defaults = defaults
        defaultPreferences = Self.decode(defaults?.data(forKey: Self.defaultKey)) ?? PanelPreferences()
        defaultPreferences.clickThrough = false
    }

    /// Only pre-existing hosts may adopt the legacy shared configuration.
    public func register(hostID: UUID, existing: Bool) {
        guard registered.insert(hostID).inserted else { return }
        let key = Self.hostKey(hostID)
        if let stored = Self.decode(defaults?.data(forKey: key)) {
            overrides[hostID] = stored
        } else if existing, defaults?.object(forKey: Self.inheritanceKey(hostID)) == nil,
                  let legacy = Self.decode(defaults?.data(forKey: "panel.v1")) {
            overrides[hostID] = legacy
            persist(legacy, key: key)
        }
        defaults?.set(overrides[hostID] == nil, forKey: Self.inheritanceKey(hostID))
    }

    public func usesDefaults(hostID: UUID) -> Bool { overrides[hostID] == nil }
    public func preferences(hostID: UUID) -> PanelPreferences { overrides[hostID] ?? defaultPreferences }

    public func updateDefaults(_ update: (inout PanelPreferences) -> Void) {
        update(&defaultPreferences)
        // Interaction recovery is always available and never inherited as click-through.
        defaultPreferences.clickThrough = false
        persist(defaultPreferences, key: Self.defaultKey)
    }

    public func setOverride(_ preferences: PanelPreferences, hostID: UUID) {
        registered.insert(hostID)
        overrides[hostID] = preferences
        persist(preferences, key: Self.hostKey(hostID))
        defaults?.set(false, forKey: Self.inheritanceKey(hostID))
    }

    /// Returning to defaults discards the previous override explicitly.
    public func useDefaults(hostID: UUID) {
        registered.insert(hostID)
        overrides.removeValue(forKey: hostID)
        defaults?.removeObject(forKey: Self.hostKey(hostID))
        defaults?.set(true, forKey: Self.inheritanceKey(hostID))
    }

    public func remove(hostID: UUID) {
        registered.remove(hostID)
        overrides.removeValue(forKey: hostID)
        defaults?.removeObject(forKey: Self.hostKey(hostID))
        defaults?.removeObject(forKey: Self.inheritanceKey(hostID))
    }

    private static func hostKey(_ id: UUID) -> String { "panel.host.\(id).v1" }
    private static func inheritanceKey(_ id: UUID) -> String { "panel.inherits.\(id).v1" }
    private static func decode(_ data: Data?) -> PanelPreferences? {
        data.flatMap { try? JSONDecoder().decode(PanelPreferences.self, from: $0) }
    }
    private func persist(_ preferences: PanelPreferences, key: String) {
        if let data = try? JSONEncoder().encode(preferences) { defaults?.set(data, forKey: key) }
    }
}
