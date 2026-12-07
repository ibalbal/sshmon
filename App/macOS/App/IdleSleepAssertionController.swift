import Foundation
import IOKit.pwr_mgt
import Observation
import SSHMonShared

/// Abstraction over IOKit power management assertions so unit tests run
/// deterministically inside the sandbox without calling real IOKit APIs.
protocol IdleSleepAssertionBackend: Sendable {
    func acquirePreventUserIdleSystemSleep(reason: String) -> IOPMAssertionID?
    func releaseAssertion(id: IOPMAssertionID)
}

struct IOKitIdleSleepAssertionBackend: IdleSleepAssertionBackend {
    func acquirePreventUserIdleSystemSleep(reason: String) -> IOPMAssertionID? {
        var assertionID = IOPMAssertionID(0)
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &assertionID
        )
        return status == kIOReturnSuccess ? assertionID : nil
    }

    func releaseAssertion(id: IOPMAssertionID) {
        _ = IOPMAssertionRelease(id)
    }
}

private final class IdleSleepAssertionTokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private let backend: any IdleSleepAssertionBackend
    private var assertionID: IOPMAssertionID?

    init(backend: any IdleSleepAssertionBackend) {
        self.backend = backend
    }

    var isHeld: Bool {
        lock.withLock { assertionID != nil }
    }

    @discardableResult
    func acquireIfNeeded(reason: String) -> Bool {
        lock.withLock {
            if assertionID != nil { return true }
            if let acquired = backend.acquirePreventUserIdleSystemSleep(reason: reason) {
                assertionID = acquired
                return true
            }
            return false
        }
    }

    func releaseIfHeld() {
        let toRelease: IOPMAssertionID? = lock.withLock {
            let current = assertionID
            assertionID = nil
            return current
        }
        if let toRelease {
            backend.releaseAssertion(id: toRelease)
        }
    }

    deinit {
        releaseIfHeld()
    }
}

/// Manages an IOKit `kIOPMAssertionTypePreventUserIdleSystemSleep` assertion
/// while local/managed terminal or Agent sessions are active.
///
/// Honest power boundary (Master Plan Section 5.2): this prevents **user-idle
/// system sleep** only and does **not** prevent deep sleep when a MacBook lid
/// is closed on battery power.
@MainActor
@Observable
final class IdleSleepAssertionController {
    static let defaultsKey = "power.prevent-idle-sleep-active-sessions.v1"

    private(set) var isEnabled: Bool
    private(set) var activeSessionCount: Int = 0
    private(set) var isAssertionActive: Bool = false
    private(set) var isTerminating: Bool = false

    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let persistPreference: Bool
    @ObservationIgnored private let tokenBox: IdleSleepAssertionTokenBox

    init(
        isEnabled: Bool? = nil,
        defaults: UserDefaults? = .standard,
        persistPreference: Bool = true,
        backend: any IdleSleepAssertionBackend = IOKitIdleSleepAssertionBackend()
    ) {
        self.defaults = defaults
        self.persistPreference = persistPreference
        self.tokenBox = IdleSleepAssertionTokenBox(backend: backend)
        if let isEnabled {
            self.isEnabled = isEnabled
        } else if let defaults {
            self.isEnabled = defaults.object(forKey: Self.defaultsKey) as? Bool ?? false
        } else {
            self.isEnabled = false
        }
    }

    /// Readable idle-sleep status string suitable for the menu bar or settings row.
    /// Returns `nil` when no assertion is actively held.
    var statusText: String? {
        guard isAssertionActive, activeSessionCount > 0 else { return nil }
        return "因 \(activeSessionCount) 个活跃会话保持唤醒"
    }

    /// Honest disclosure clarifying idle-sleep-only scope.
    var scopeDisclaimer: String {
        "仅阻止系统空闲休眠，无法阻止 MacBook 使用电池合盖后的系统睡眠。"
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        if persistPreference {
            defaults?.set(enabled, forKey: Self.defaultsKey)
        }
        reconcile()
    }

    func updateActiveSessionCount(_ count: Int) {
        let clamped = max(0, count)
        guard activeSessionCount != clamped else { return }
        activeSessionCount = clamped
        reconcile()
    }

    func releaseForTermination() {
        isTerminating = true
        tokenBox.releaseIfHeld()
        isAssertionActive = false
    }

    private func reconcile() {
        let shouldHold = !isTerminating && isEnabled && activeSessionCount > 0
        if shouldHold {
            let reason = "\(BrandConstants.displayName) active sessions idle-sleep prevention"
            isAssertionActive = tokenBox.acquireIfNeeded(reason: reason)
        } else {
            tokenBox.releaseIfHeld()
            isAssertionActive = false
        }
    }
}
