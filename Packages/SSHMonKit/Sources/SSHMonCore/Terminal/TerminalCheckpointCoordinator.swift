import Darwin
import Foundation
import os

private final class TerminalCheckpointCoordinatorRegistry: @unchecked Sendable {
    private final class WeakBox {
        weak var value: TerminalCheckpointCoordinator?
        init(_ value: TerminalCheckpointCoordinator) { self.value = value }
    }

    static let shared = TerminalCheckpointCoordinatorRegistry()
    #if DEBUG
    static let beforeInitialScanHookLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    #endif

    private let lock = NSLock()
    private var entries: [String: WeakBox] = [:]

    func coordinator(for directory: URL) -> TerminalCheckpointCoordinator {
        let canonicalPath = Self.canonicalDirectoryKey(for: directory)
        let (coordinator, needsInitialScan): (TerminalCheckpointCoordinator, Bool) = {
            lock.lock()
            defer { lock.unlock() }
            if let existing = entries[canonicalPath]?.value { return (existing, false) }
            let created = TerminalCheckpointCoordinator(directory: directory)
            entries[canonicalPath] = WeakBox(created)
            entries = entries.filter { $0.value.value != nil }
            return (created, true)
        }()
        #if DEBUG
        if needsInitialScan, let hook = Self.beforeInitialScanHookLock.withLock({ $0 }) {
            hook()
        }
        #endif
        return coordinator
    }

    private static func canonicalDirectoryKey(for url: URL) -> String {
        var current = url.standardizedFileURL
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            tail.append(current.lastPathComponent)
            current = parent
        }
        var basePath: String
        if let resolved = realpath(current.path, nil) {
            basePath = String(cString: resolved)
            free(resolved)
        } else {
            basePath = current.resolvingSymlinksInPath().path
        }
        for component in tail.reversed() {
            basePath = (basePath == "/") ? ("/" + component) : (basePath + "/" + component)
        }
        return basePath
    }
}

/// One physical directory lease and one recoverable catalog. All rights belong to F0.
final class TerminalCheckpointCoordinator: @unchecked Sendable {
    static let fileExtension = "checkpoint"
    let directory: URL
    let authority: TerminalCheckpointAuthority
    let disk = NSLock()
    var lease: Int32 = -1
    var scanned = false
    var catalog: [UUID: Entry] = [:]
    let lock = NSLock()
    var activeStagingNames: Set<String> = []

    static func shared(for directory: URL) -> TerminalCheckpointCoordinator {
        TerminalCheckpointCoordinatorRegistry.shared.coordinator(for: directory)
    }

    #if DEBUG
    static func setBeforeInitialScanHookForTesting(_ hook: (@Sendable () -> Void)?) {
        TerminalCheckpointCoordinatorRegistry.beforeInitialScanHookLock.withLock { $0 = hook }
    }
    #endif

    fileprivate init(directory: URL) {
        self.directory = directory
        authority = .shared(for: directory)
    }

    deinit { if lease >= 0 { close(lease) } }

    struct Controller {
        let access: AirTTYCheckpointAccess?
        let login: CheckpointLogin?
        let onAccountInvalidated: @Sendable () -> Void
        var history: Bool
        var shutdown = false
        var forgotten = false
        var attached = false
        var binding: CheckpointBinding?
    }
    var controllers: [UUID: Controller] = [:]

    func registerController(id: UUID, history: Bool, scope: TerminalSessionScope,
                            onAccountInvalidated: @escaping @Sendable () -> Void) -> Bool {
        lock.withLock {
            let invalid = !scope.isLive
            controllers[id] = Controller(access: scope.access, login: scope.connection?.login, onAccountInvalidated: onAccountInvalidated,
                                         history: history, forgotten: invalid, binding: scope.binding)
            return invalid
        }
    }

    func unregisterController(id: UUID) {
        let removed = lock.withLock { controllers.removeValue(forKey: id) }
        if let binding = removed?.binding { authority.end(binding) }
    }

    func invalidateController(id: UUID, forgotten: Bool, historyOnly: Bool, shutdown: Bool) {
        lock.withLock {
            guard var slot = controllers[id] else { return }
            slot.forgotten = slot.forgotten || forgotten
            slot.history = slot.history || historyOnly
            slot.shutdown = slot.shutdown || shutdown
            if let binding = slot.binding {
                authority.stopSaving(binding)
            }
            controllers[id] = slot
        }
    }

    func controllerSnapshot(id: UUID) -> TerminalCheckpointControllerSnapshot {
        lock.withLock {
            let slot = controllers[id]
            let valid = slot?.access.map(authority.isCurrent) ?? false
            return .init(isEligible: slot?.binding.map(authority.isCurrent) ?? false,
                         hasAttachedOnce: slot?.attached ?? false, bindingSerial: slot?.binding?.serial ?? 0,
                         isForgotten: (slot?.forgotten ?? true) || (!valid && slot?.access != nil),
                         isHistoryOnly: slot?.history ?? false, isShutdown: slot?.shutdown ?? true, accountValid: valid)
        }
    }

}
