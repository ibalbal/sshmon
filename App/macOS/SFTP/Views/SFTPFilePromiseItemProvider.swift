import AppKit
import Foundation
import Quartz
import QuickLookUI
import SwiftUI
import UniformTypeIdentifiers
import SSHMonCore
import SSHMonSSHMac

// MARK: - Finder Drag-Out File Promise Support

enum SFTPFilePromiseItemProvider {
    private final class CompletionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: ((URL?, Bool, (any Error)?) -> Void)?

        init(_ handler: @escaping (URL?, Bool, (any Error)?) -> Void) {
            self.handler = handler
        }

        func finish(_ url: URL?, _ inPlace: Bool, _ error: (any Error)?) {
            let callback = lock.withLock { () -> ((URL?, Bool, (any Error)?) -> Void)? in
                defer { handler = nil }
                return handler
            }
            callback?(url, inPlace, error)
        }
    }

    static func stagePromisedFile(
        for entry: SFTPDirectoryEntry,
        in baseDirectory: URL = FileManager.default.temporaryDirectory,
        performDownload: @escaping @Sendable (SFTPDirectoryEntry, URL) async throws -> Void
    ) async throws -> (stagingDir: URL, stagedURL: URL) {
        // A hostile server may return `../x` or `a/b` in SSH_FXP_NAME; never let it
        // escape the private staging directory.
        _ = try SFTPPath.validateSingleName(entry.name)
        let stagingDir = baseDirectory
            .appendingPathComponent("sshmon-dragout-\(UUID().uuidString)", isDirectory: true)
        let stagedURL = stagingDir.appendingPathComponent(entry.name)
        try FileManager.default.createDirectory(
            at: stagingDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        do {
            try await performDownload(entry, stagedURL)
            let isDirectory = (try? stagedURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int16(isDirectory ? 0o700 : 0o600))],
                ofItemAtPath: stagedURL.path
            )
            return (stagingDir, stagedURL)
        } catch {
            try? FileManager.default.removeItem(at: stagingDir)
            throw error
        }
    }

    static func make(
        for entry: SFTPDirectoryEntry,
        performDownload: @escaping @Sendable (SFTPDirectoryEntry, URL) async throws -> Void
    ) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = entry.name
        let contentType: UTType
        if entry.navigatesAsDirectory {
            contentType = .folder
        } else {
            let ext = (entry.name as NSString).pathExtension
            let candidateType = ext.isEmpty ? nil : UTType(filenameExtension: ext)
            contentType = (candidateType?.isDynamic == false ? candidateType : nil) ?? .data
        }
        provider.registerFileRepresentation(
            forTypeIdentifier: contentType.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            let box = CompletionBox(completion)
            let progress = Progress(totalUnitCount: max(1, Int64(entry.size ?? 1)))
            let task = Task {
                do {
                    let (stagingDir, stagedURL) = try await stagePromisedFile(
                        for: entry,
                        performDownload: performDownload
                    )
                    progress.completedUnitCount = progress.totalUnitCount
                    box.finish(stagedURL, false, nil)
                    try? await Task.sleep(for: .seconds(2))
                    try? FileManager.default.removeItem(at: stagingDir)
                } catch {
                    box.finish(nil, false, error)
                }
            }
            progress.cancellationHandler = {
                task.cancel()
            }
            return progress
        }
        provider.registerObject(entry.path as NSString, visibility: .ownProcess)
        return provider
    }


    static func extractDroppedFileURLs(from providers: [NSItemProvider], completion: @escaping ([URL]) -> Void) {
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var urls: [URL] = []
            func append(_ url: URL) {
                lock.lock(); urls.append(url); lock.unlock()
            }
        }
        let box = Box()
        let group = DispatchGroup()
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL {
                    box.append(url)
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            if !box.urls.isEmpty {
                completion(box.urls)
            }
        }
    }
}
