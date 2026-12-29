import Foundation
import SSHMonSSHMac
import SSHMonShared

/// Build-track sandbox policy evaluated inside `SSHMonApp` target where `SSHMON_MAS` is defined.
enum MacCopilotBuildTrack {
    static var sandboxPolicy: AirTTYCopilotSandboxPolicy {
        #if SSHMON_MAS
        return .appStoreSandboxRestricted
        #else
        return .directSubprocessAllowed
        #endif
    }
}

/// User-configurable Soul Copilot preferences persisted exclusively via injected `AirTTYPreferences`.
struct MacCopilotPreferences: Equatable, Sendable {
    private enum Keys {
        static let enabled = "copilot.v3.enabled"
        static let inlineCompletion = "copilot.v3.inlineCompletionEnabled"
        static let riskPreview = "copilot.v3.riskPreviewEnabled"
        static let autoErrorDiagnosis = "copilot.v3.autoErrorDiagnosisEnabled"
        static let customModelDirectory = "copilot.v3.customModelDirectory"
        static let customServerPath = "copilot.v3.customServerPath"
    }

    var isEnabled: Bool = true
    var inlineCompletionEnabled: Bool = true
    var riskPreviewEnabled: Bool = true
    var autoErrorDiagnosisEnabled: Bool = true
    var customModelDirectory: String = ""
    var customServerPath: String = ""

    static func load(from preferences: AirTTYPreferences, isDemo: Bool) -> MacCopilotPreferences {
        guard !isDemo else {
            return MacCopilotPreferences(isEnabled: false)
        }
        var prefs = MacCopilotPreferences()
        if let v = preferences.object(forKey: Keys.enabled) as? NSNumber {
            prefs.isEnabled = v.boolValue
        }
        if let v = preferences.object(forKey: Keys.inlineCompletion) as? NSNumber {
            prefs.inlineCompletionEnabled = v.boolValue
        }
        if let v = preferences.object(forKey: Keys.riskPreview) as? NSNumber {
            prefs.riskPreviewEnabled = v.boolValue
        }
        if let v = preferences.object(forKey: Keys.autoErrorDiagnosis) as? NSNumber {
            prefs.autoErrorDiagnosisEnabled = v.boolValue
        }
        prefs.customModelDirectory = preferences.string(forKey: Keys.customModelDirectory) ?? ""
        prefs.customServerPath = preferences.string(forKey: Keys.customServerPath) ?? ""
        return prefs
    }

    func save(to preferences: AirTTYPreferences, isDemo: Bool) {
        guard !isDemo else { return }
        preferences.set(isEnabled, forKey: Keys.enabled)
        preferences.set(inlineCompletionEnabled, forKey: Keys.inlineCompletion)
        preferences.set(riskPreviewEnabled, forKey: Keys.riskPreview)
        preferences.set(autoErrorDiagnosisEnabled, forKey: Keys.autoErrorDiagnosis)
        if customModelDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            preferences.removeObject(forKey: Keys.customModelDirectory)
        } else {
            preferences.set(customModelDirectory, forKey: Keys.customModelDirectory)
        }
        if customServerPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            preferences.removeObject(forKey: Keys.customServerPath)
        } else {
            preferences.set(customServerPath, forKey: Keys.customServerPath)
        }
    }
}
