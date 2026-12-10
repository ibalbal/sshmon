import Foundation

extension SFTPStreamClient {
    public func uploadFile(
        localURL: URL,
        remotePath: String,
        allowResume: Bool = true,
        discardStagingOnCancel: Bool = false,
        progress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws {
        try await executeResumableUpload(
            localURL: localURL,
            remotePath: remotePath,
            allowResume: allowResume,
            discardStagingOnCancel: discardStagingOnCancel,
            progress: progress
        )
    }

    public func uploadItem(
        localURL: URL,
        remoteParentDirectory: String,
        overrideName: String? = nil,
        allowResume: Bool = true,
        discardStagingOnCancel: Bool = false,
        progress: (@Sendable (UInt64, UInt64) -> Void)? = nil
    ) async throws {
        let totalBytes = Self.computeLocalTotalSize(at: localURL)
        let counter = SFTPTransferByteAccumulator(total: totalBytes, callback: progress)
        try await uploadItemRecursive(
            localURL: localURL,
            remoteParentDirectory: remoteParentDirectory,
            overrideName: overrideName,
            allowResume: allowResume,
            discardStagingOnCancel: discardStagingOnCancel,
            accumulator: counter,
            depth: 0
        )
    }

    private func uploadItemRecursive(
        localURL: URL,
        remoteParentDirectory: String,
        overrideName: String? = nil,
        allowResume: Bool,
        discardStagingOnCancel: Bool,
        accumulator: SFTPTransferByteAccumulator,
        depth: Int
    ) async throws {
        guard depth <= 32 else {
            throw SFTPError.localFileError("本地文件夹层级过深。")
        }
        if Task.isCancelled { throw SFTPError.cancelled }
        let rawName = (depth == 0 ? overrideName : nil) ?? localURL.lastPathComponent
        let name = try SFTPPath.validateSingleName(rawName)
        let remoteTarget = SFTPPath.join(remoteParentDirectory, name)
        let values = try localURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        if values.isSymbolicLink == true {
            return
        }
        if values.isDirectory == true {
            do {
                _ = try await stat(remoteTarget, followSymlinks: true)
            } catch SFTPError.remoteStatus(code: SFTPError.statusNoSuchFile, _) {
                try await makeDirectory(remoteTarget, permissions: 0o755)
            }
            let children = try FileManager.default.contentsOfDirectory(
                at: localURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
                options: []
            )
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                try await uploadItemRecursive(
                    localURL: child,
                    remoteParentDirectory: remoteTarget,
                    allowResume: allowResume,
                    discardStagingOnCancel: discardStagingOnCancel,
                    accumulator: accumulator,
                    depth: depth + 1
                )
            }
        } else {
            let reporter = accumulator.makeFileProgressHandler()
            try await uploadFile(
                localURL: localURL,
                remotePath: remoteTarget,
                allowResume: allowResume,
                discardStagingOnCancel: discardStagingOnCancel
            ) { current, _ in
                reporter(current)
            }
        }
    }
}

final class SFTPTransferByteAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var transferred: UInt64 = 0
    private let total: UInt64?
    private let callback: (@Sendable (UInt64, UInt64) -> Void)?
    private let optionalCallback: (@Sendable (UInt64, UInt64?) -> Void)?

    init(total: UInt64, callback: (@Sendable (UInt64, UInt64) -> Void)?) {
        self.total = total
        self.callback = callback
        self.optionalCallback = nil
    }

    init(total: UInt64?, optionalCallback: (@Sendable (UInt64, UInt64?) -> Void)?) {
        self.total = total
        self.callback = nil
        self.optionalCallback = optionalCallback
    }

    func add(_ delta: UInt64) {
        lock.lock()
        transferred += delta
        let current = transferred
        lock.unlock()
        if let callback, let total {
            callback(current, max(current, total))
        }
        optionalCallback?(current, total)
    }

    func makeFileProgressHandler() -> @Sendable (UInt64) -> Void {
        final class FileDeltaBox: @unchecked Sendable {
            let lock = NSLock()
            var lastReported: UInt64 = 0
        }
        let box = FileDeltaBox()
        return { [self] current in
            let delta: UInt64 = box.lock.withLock {
                guard current > box.lastReported else { return 0 }
                let d = current - box.lastReported
                box.lastReported = current
                return d
            }
            if delta > 0 {
                self.add(delta)
            }
        }
    }
}
