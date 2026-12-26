import AppKit
import os

enum MonitorDockSystemEvent {
    case otherApplicationActivated(pid_t)
    case mouseDown(window: NSWindow?)
    case screenParametersChanged
    case menuTrackingChanged(Bool)
}

/// Thread-safe, idempotent cancellation token so `@MainActor` owners can tear down
/// timers and desktop observers safely from `nonisolated deinit`.
final class MonitorDockCancellationHandle: Sendable {
    private let cancelAction: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

    init(_ action: @escaping @Sendable () -> Void) {
        self.cancelAction = OSAllocatedUnfairLock(initialState: action)
    }

    func cancel() {
        let action = cancelAction.withLock { state -> (@Sendable () -> Void)? in
            let current = state
            state = nil
            return current
        }
        // Always invoke teardown strictly outside the lock.
        action?()
    }
}

@MainActor
protocol MonitorDockEnvironment: AnyObject {
    var currentTime: TimeInterval { get }
    func pointerLocation() -> CGPoint
    func reduceMotionEnabled() -> Bool
    func schedule(
        after delay: TimeInterval,
        action: @escaping @MainActor () -> Void
    ) -> MonitorDockCancellationHandle
    func scheduleRepeating(
        interval: TimeInterval,
        tolerance: TimeInterval,
        action: @escaping @MainActor () -> Void
    ) -> MonitorDockCancellationHandle
    func observeSystemEvents(
        _ handler: @escaping @MainActor (MonitorDockSystemEvent) -> Void
    ) -> MonitorDockCancellationHandle
}

/// Production desktop boundary backed by `ProcessInfo.systemUptime`, `NSEvent`,
/// `NSWorkspace`, `NotificationCenter`, and main-RunLoop timers.
@MainActor
final class LiveMonitorDockEnvironment: MonitorDockEnvironment {
    private struct OwnedTimer: @unchecked Sendable {
        let timer: Timer
    }

    private struct OwnedMonitorTokens: @unchecked Sendable {
        let local: Any?
        let global: Any?
    }

    private final class TimerState: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var timer: Timer?

        func attach(_ next: Timer) {
            let orphan: Timer? = lock.withLock {
                if cancelled { return next }
                let previous = timer
                timer = next
                return previous
            }
            if let orphan {
                Self.invalidateOnMain(OwnedTimer(timer: orphan))
            }
        }

        func claimOneShotFire() -> Bool {
            lock.withLock {
                guard !cancelled else { return false }
                cancelled = true
                timer = nil
                return true
            }
        }

        func isCancelled() -> Bool {
            lock.withLock { cancelled }
        }

        func cancel() {
            let active: Timer? = lock.withLock {
                cancelled = true
                let current = timer
                timer = nil
                return current
            }
            if let active {
                Self.invalidateOnMain(OwnedTimer(timer: active))
            }
        }

        private static func invalidateOnMain(_ owned: OwnedTimer) {
            if Thread.isMainThread {
                owned.timer.invalidate()
            } else {
                DispatchQueue.main.async { owned.timer.invalidate() }
            }
        }
    }

    private final class ObserverState: @unchecked Sendable {
        private struct Snapshot {
            let notificationCenter: NotificationCenter
            let workspaceNotificationCenter: NotificationCenter
            let notifications: [NSObjectProtocol]
            let workspace: NSObjectProtocol?
            let monitors: OwnedMonitorTokens
        }

        private let lock = NSLock()
        private let notificationCenter: NotificationCenter
        private let workspaceNotificationCenter: NotificationCenter
        private var cancelled = false
        private var notifications: [NSObjectProtocol] = []
        private var workspace: NSObjectProtocol?
        private var localMouse: Any?
        private var globalMouse: Any?

        init(notificationCenter: NotificationCenter, workspaceNotificationCenter: NotificationCenter) {
            self.notificationCenter = notificationCenter
            self.workspaceNotificationCenter = workspaceNotificationCenter
        }

        func isCancelled() -> Bool {
            lock.withLock { cancelled }
        }

        func store(
            notifications: [NSObjectProtocol],
            workspace: NSObjectProtocol?,
            localMouse: Any?,
            globalMouse: Any?
        ) {
            let teardownNow: Snapshot? = lock.withLock {
                if cancelled {
                    return Snapshot(
                        notificationCenter: notificationCenter,
                        workspaceNotificationCenter: workspaceNotificationCenter,
                        notifications: notifications,
                        workspace: workspace,
                        monitors: OwnedMonitorTokens(local: localMouse, global: globalMouse)
                    )
                }
                self.notifications = notifications
                self.workspace = workspace
                self.localMouse = localMouse
                self.globalMouse = globalMouse
                return nil
            }
            if let teardownNow {
                Self.removeAll(teardownNow)
            }
        }

        func cancel() {
            let snapshot: Snapshot = lock.withLock {
                let captured = Snapshot(
                    notificationCenter: notificationCenter,
                    workspaceNotificationCenter: workspaceNotificationCenter,
                    notifications: notifications,
                    workspace: workspace,
                    monitors: OwnedMonitorTokens(local: localMouse, global: globalMouse)
                )
                cancelled = true
                notifications.removeAll()
                workspace = nil
                localMouse = nil
                globalMouse = nil
                return captured
            }
            Self.removeAll(snapshot)
        }

        private static func removeAll(_ snapshot: Snapshot) {
            for observer in snapshot.notifications {
                snapshot.notificationCenter.removeObserver(observer)
            }
            if let workspace = snapshot.workspace {
                snapshot.workspaceNotificationCenter.removeObserver(workspace)
            }
            let monitors = snapshot.monitors
            guard monitors.local != nil || monitors.global != nil else { return }
            let removeMonitors: @Sendable () -> Void = {
                if let local = monitors.local { NSEvent.removeMonitor(local) }
                if let global = monitors.global { NSEvent.removeMonitor(global) }
            }
            if Thread.isMainThread {
                removeMonitors()
            } else {
                DispatchQueue.main.async(execute: removeMonitors)
            }
        }
    }

    typealias TimerFactory = @MainActor (TimeInterval, Bool, @escaping @Sendable (Timer) -> Void) -> Timer

    private let notificationCenter: NotificationCenter
    private let workspaceNotificationCenter: NotificationCenter
    private let makeTimer: TimerFactory

    init(
        notificationCenter: NotificationCenter = .default,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        makeTimer: @escaping TimerFactory = { interval, repeats, block in
            Timer(timeInterval: interval, repeats: repeats, block: block)
        }
    ) {
        self.notificationCenter = notificationCenter
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.makeTimer = makeTimer
    }

    var currentTime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func pointerLocation() -> CGPoint { NSEvent.mouseLocation }

    func reduceMotionEnabled() -> Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    func schedule(
        after delay: TimeInterval,
        action: @escaping @MainActor () -> Void
    ) -> MonitorDockCancellationHandle {
        let state = TimerState()
        let timer = makeTimer(max(0, delay), false) { timer in
            guard state.claimOneShotFire() else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated { action() }
        }
        state.attach(timer)
        RunLoop.main.add(timer, forMode: .common)
        return MonitorDockCancellationHandle { state.cancel() }
    }

    func scheduleRepeating(
        interval: TimeInterval,
        tolerance: TimeInterval,
        action: @escaping @MainActor () -> Void
    ) -> MonitorDockCancellationHandle {
        let state = TimerState()
        let timer = makeTimer(max(0.001, interval), true) { timer in
            guard !state.isCancelled() else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated { action() }
        }
        timer.tolerance = max(0, tolerance)
        state.attach(timer)
        RunLoop.main.add(timer, forMode: .common)
        return MonitorDockCancellationHandle { state.cancel() }
    }

    func observeSystemEvents(
        _ handler: @escaping @MainActor (MonitorDockSystemEvent) -> Void
    ) -> MonitorDockCancellationHandle {
        let state = ObserverState(
            notificationCenter: notificationCenter,
            workspaceNotificationCenter: workspaceNotificationCenter
        )
        let wsObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard !state.isCancelled(),
                  let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            MainActor.assumeIsolated {
                handler(.otherApplicationActivated(app.processIdentifier))
            }
        }
        let notifications: [NSObjectProtocol] = [
            notificationCenter.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    guard !state.isCancelled() else { return }
                    handler(.screenParametersChanged)
                }
            },
            notificationCenter.addObserver(
                forName: NSMenu.didBeginTrackingNotification,
                object: nil,
                queue: .main
            ) { _ in
                guard !state.isCancelled() else { return }
                MainActor.assumeIsolated { handler(.menuTrackingChanged(true)) }
            },
            notificationCenter.addObserver(
                forName: NSMenu.didEndTrackingNotification,
                object: nil,
                queue: .main
            ) { _ in
                guard !state.isCancelled() else { return }
                MainActor.assumeIsolated { handler(.menuTrackingChanged(false)) }
            }
        ]
        let localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            if !state.isCancelled() {
                MainActor.assumeIsolated { handler(.mouseDown(window: event.window)) }
            }
            return event
        }
        let globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { _ in
            Task { @MainActor in
                guard !state.isCancelled() else { return }
                handler(.mouseDown(window: nil))
            }
        }
        state.store(
            notifications: notifications,
            workspace: wsObserver,
            localMouse: localMonitor,
            globalMouse: globalMonitor
        )
        return MonitorDockCancellationHandle { state.cancel() }
    }
}
