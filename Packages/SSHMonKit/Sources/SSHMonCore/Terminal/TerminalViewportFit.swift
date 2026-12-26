import Foundation
import os

/// Authoritative PTY resize permission derived from the confirmed host control state
/// and live attachment lifecycle (`mesh/ptyhost/attach_input.go:124-132`).
public enum TerminalResizePermission: Sendable, Equatable, Hashable {
    /// Confirmed controller of the live PTY attachment.
    case controller
    /// Non-controller shared writer (`role == .observer && writeMode == "shared"`):
    /// permitted to commit explicit live local resizes, distinct from controller ownership.
    case sharedWriter
    /// Exclusive read-only observer, unconfirmed control state, or non-attached/history-only session.
    case none

    public var canResize: Bool {
        switch self {
        case .controller, .sharedWriter:
            true
        case .none:
            false
        }
    }
}

/// Core-owned immutable facts fed into stateless `ViewportFit.resolve(...)`.
public struct ViewportFitFacts: Sendable, Equatable, Hashable {
    public let isLiveAttached: Bool
    public let authoritativeGrid: TerminalSize
    public let controlRole: TerminalControlRole
    public let resizePermission: TerminalResizePermission

    public init(
        isLiveAttached: Bool,
        authoritativeGrid: TerminalSize,
        controlRole: TerminalControlRole,
        resizePermission: TerminalResizePermission
    ) {
        self.isLiveAttached = isLiveAttached
        self.authoritativeGrid = authoritativeGrid
        self.controlRole = controlRole
        self.resizePermission = resizePermission
    }

    public var canResize: Bool {
        isLiveAttached && resizePermission.canResize
    }
}

/// Stateless synchronous viewport fit classification evaluated on `@MainActor` from Core facts,
/// local viewport cell capacity, and local interaction/layout timing (zero network-ACK pending state).
public enum ViewportFit: Sendable, Equatable, Hashable {
    public enum ConstraintReason: Sendable, Equatable, Hashable {
        /// Client lacks host resize permission (exclusive observer or unconfirmed control state).
        case notResizable
        /// Client has resize permission, but the authoritative remote grid still differs after
        /// interaction ended and `settleWindow` elapsed (e.g. host-clamped, dropped, or peer-sized).
        case differentGrid
    }

    /// Session is not live-attached (connecting, reconnecting, restored, history-only, ended, or demo).
    case inactive
    /// Authoritative remote grid equals local viewport capacity.
    case matched
    /// Client can resize and local geometry is actively changing or inside the bounded `settleWindow`.
    /// Presentation keeps natural `1.0` scale (with 2D overflow/pan bounds preserved) and suppresses
    /// size-mismatch chrome.
    case converging(target: TerminalSize)
    /// Authoritative remote grid differs from local viewport capacity and is non-resizable or settled.
    /// Presentation enables GPU auto-fit scaling down to readable font floor and surfaces constrained UI.
    case constrained(remote: TerminalSize, reason: ConstraintReason)

    public static let defaultSettleWindow: Duration = .milliseconds(500)

    /// True strictly for `.constrained`: GPU auto-fit scaling is suppressed during `.converging`,
    /// `.matched`, and `.inactive`.
    public var allowsAutoFitScale: Bool {
        switch self {
        case .constrained:
            true
        case .inactive, .matched, .converging:
            false
        }
    }

    public var constrainedRemoteSize: TerminalSize? {
        if case .constrained(let remote, _) = self { return remote }
        return nil
    }

    public var isConverging: Bool {
        if case .converging = self { return true }
        return false
    }

    public var isConstrained: Bool {
        if case .constrained = self { return true }
        return false
    }

    public static func resolve(
        facts: ViewportFitFacts?,
        localCapacity: TerminalSize,
        interactionActive: Bool,
        lastLocalLayoutChangeAt: ContinuousClock.Instant?,
        now: ContinuousClock.Instant,
        settleWindow: Duration = defaultSettleWindow
    ) -> ViewportFit {
        guard let facts, facts.isLiveAttached else {
            return .inactive
        }
        let clampedLocal = TerminalSize(cols: max(2, localCapacity.cols), rows: max(1, localCapacity.rows))
        if facts.authoritativeGrid == clampedLocal {
            return .matched
        }
        guard facts.canResize else {
            return .constrained(remote: facts.authoritativeGrid, reason: .notResizable)
        }
        if interactionActive {
            return .converging(target: clampedLocal)
        }
        if let changedAt = lastLocalLayoutChangeAt, settleWindow > .zero {
            let elapsed = changedAt.duration(to: now)
            if elapsed < settleWindow {
                return .converging(target: clampedLocal)
            }
        }
        return .constrained(remote: facts.authoritativeGrid, reason: .differentGrid)
    }

    /// Remaining duration before a non-drag `.converging` window settles to `.constrained`,
    /// or `nil` when no settle timer is needed.
    public static func remainingSettleDuration(
        facts: ViewportFitFacts?,
        localCapacity: TerminalSize,
        interactionActive: Bool,
        lastLocalLayoutChangeAt: ContinuousClock.Instant?,
        now: ContinuousClock.Instant,
        settleWindow: Duration = defaultSettleWindow
    ) -> Duration? {
        guard !interactionActive,
              let facts, facts.isLiveAttached, facts.canResize,
              let changedAt = lastLocalLayoutChangeAt,
              settleWindow > .zero else {
            return nil
        }
        let clampedLocal = TerminalSize(cols: max(2, localCapacity.cols), rows: max(1, localCapacity.rows))
        guard facts.authoritativeGrid != clampedLocal else {
            return nil
        }
        let elapsed = changedAt.duration(to: now)
        let remaining = settleWindow - elapsed
        return remaining > .zero ? remaining : nil
    }
}

/// Injectable one-shot timer token for bounded `ViewportFit` settle ticks.
public protocol ViewportFitTimerToken: AnyObject, Sendable {
    func cancel()
}

/// Injectable `@MainActor` monotonic clock and one-shot scheduler for deterministic `ViewportFit` tests.
@MainActor
public protocol ViewportFitClock {
    var now: ContinuousClock.Instant { get }
    func scheduleOneShot(
        after delay: Duration,
        handler: @escaping @MainActor () -> Void
    ) -> any ViewportFitTimerToken
}

@MainActor
public struct SystemViewportFitClock: ViewportFitClock {
    public init() {}

    private final class DispatchTimerToken: ViewportFitTimerToken {
        private let lock = OSAllocatedUnfairLock<DispatchSourceTimer?>(initialState: nil)
        init(_ timer: DispatchSourceTimer) { lock.withLock { $0 = timer } }
        func cancel() {
            let timer = lock.withLock { current -> DispatchSourceTimer? in
                let existing = current
                current = nil
                return existing
            }
            timer?.cancel()
        }
        deinit { cancel() }
    }

    public var now: ContinuousClock.Instant { .now }

    public func scheduleOneShot(
        after delay: Duration,
        handler: @escaping @MainActor () -> Void
    ) -> any ViewportFitTimerToken {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        let token = DispatchTimerToken(timer)
        let clamped = delay < .zero ? .zero : delay
        let components = clamped.components
        let secsNs = components.seconds.multipliedReportingOverflow(by: 1_000_000_000)
        let attosNs = components.attoseconds / 1_000_000_000
        let totalNs: Int64
        if secsNs.overflow {
            totalNs = Int64.max
        } else {
            let sum = secsNs.partialValue.addingReportingOverflow(attosNs)
            totalNs = sum.overflow ? Int64.max : max(0, sum.partialValue)
        }
        let deadline: DispatchTime = totalNs <= 0
            ? .now()
            : .now() + .nanoseconds(Int(min(totalNs, Int64(Int.max))))
        timer.schedule(deadline: deadline, leeway: .milliseconds(1))
        timer.setEventHandler { [weak token] in
            token?.cancel()
            MainActor.assumeIsolated { handler() }
        }
        timer.resume()
        return token
    }
}
