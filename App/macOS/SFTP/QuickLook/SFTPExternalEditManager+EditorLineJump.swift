import AppKit
import Foundation

extension SFTPExternalEditManager {
    // MARK: - Line-Aware Editor Launching (Cursor / VS Code / Zed / Sublime Text / Windsurf)

    struct KnownCodeEditorDescriptor {
        let bundleIdentifier: String
        let cliRelativePath: String
        let usesGotoFlag: Bool
        let urlScheme: String?
    }

    static let knownCodeEditors: [KnownCodeEditorDescriptor] = [
        KnownCodeEditorDescriptor(
            bundleIdentifier: "com.todesktop.230313mzl4w4u92", // Cursor
            cliRelativePath: "Contents/Resources/app/bin/cursor",
            usesGotoFlag: true,
            urlScheme: "cursor"
        ),
        KnownCodeEditorDescriptor(
            bundleIdentifier: "com.microsoft.VSCode",
            cliRelativePath: "Contents/Resources/app/bin/code",
            usesGotoFlag: true,
            urlScheme: "vscode"
        ),
        KnownCodeEditorDescriptor(
            bundleIdentifier: "com.microsoft.VSCodeInsiders",
            cliRelativePath: "Contents/Resources/app/bin/code-insiders",
            usesGotoFlag: true,
            urlScheme: "vscode-insiders"
        ),
        KnownCodeEditorDescriptor(
            bundleIdentifier: "dev.zed.Zed",
            cliRelativePath: "Contents/MacOS/cli",
            usesGotoFlag: false,
            urlScheme: "zed"
        ),
        KnownCodeEditorDescriptor(
            bundleIdentifier: "com.exafunction.windsurf",
            cliRelativePath: "Contents/Resources/app/bin/windsurf",
            usesGotoFlag: true,
            urlScheme: "windsurf"
        ),
        KnownCodeEditorDescriptor(
            bundleIdentifier: "com.sublimetext.4",
            cliRelativePath: "Contents/SharedSupport/bin/subl",
            usesGotoFlag: false,
            urlScheme: nil
        )
    ]

    static func formatLineTargetArgument(path: String, location: SFTPEditorJumpLocation) -> String {
        guard let line = location.line, line > 0 else { return path }
        if let col = location.column, col > 0 {
            return "\(path):\(line):\(col)"
        }
        return "\(path):\(line)"
    }

    static func buildEditorDeepLinkURL(scheme: String, filePath: String, location: SFTPEditorJumpLocation) -> URL? {
        guard let line = location.line, line > 0 else { return nil }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#")
        guard let encodedPath = filePath.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        let suffix = location.column.map { ":\(line):\($0)" } ?? ":\(line)"
        return URL(string: "\(scheme)://file\(encodedPath)\(suffix)")
    }

    static func openInCodeEditorAtLine(
        fileURL: URL,
        applicationURL: URL?,
        location: SFTPEditorJumpLocation
    ) async throws {
        guard location.hasLineTarget else {
            try await defaultOpenInApplication(fileURL: fileURL, applicationURL: applicationURL)
            return
        }

        let targetAppURL = applicationURL
            ?? resolvePreferredCodeEditorAppURL(for: fileURL)

        if let targetAppURL,
           let bundleID = Bundle(url: targetAppURL)?.bundleIdentifier,
           let descriptor = knownCodeEditors.first(where: { $0.bundleIdentifier == bundleID }) {
            #if !SSHMON_MAS
            let cliURL = targetAppURL.appendingPathComponent(descriptor.cliRelativePath)
            if FileManager.default.isExecutableFile(atPath: cliURL.path) {
                let targetSpec = formatLineTargetArgument(path: fileURL.path, location: location)
                let args = descriptor.usesGotoFlag ? ["--goto", targetSpec] : [targetSpec]
                let launched = await runEditorCLI(executableURL: cliURL, arguments: args)
                if launched {
                    if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                        running.activate()
                    }
                    return
                }
            }
            #endif
            if let scheme = descriptor.urlScheme,
               let deepLink = buildEditorDeepLinkURL(scheme: scheme, filePath: fileURL.path, location: location),
               NSWorkspace.shared.open(deepLink) {
                return
            }
        }

        try await defaultOpenInApplication(fileURL: fileURL, applicationURL: targetAppURL)
    }

    private static func resolvePreferredCodeEditorAppURL(for fileURL: URL) -> URL? {
        if let defaultApp = NSWorkspace.shared.urlForApplication(toOpen: fileURL),
           let defaultBundleID = Bundle(url: defaultApp)?.bundleIdentifier,
           knownCodeEditors.contains(where: { $0.bundleIdentifier == defaultBundleID }) {
            return defaultApp
        }
        for descriptor in knownCodeEditors {
            if let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: descriptor.bundleIdentifier) {
                return installed
            }
        }
        return NSWorkspace.shared.urlForApplication(toOpen: fileURL)
    }

    #if !SSHMON_MAS
    static func runEditorCLI(
        executableURL: URL,
        arguments: [String],
        timeoutSeconds: Double = 3.0
    ) async -> Bool {
        final class OneShotBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Bool, Never>?
            private var resolvedValue: Bool?

            func arm(_ cont: CheckedContinuation<Bool, Never>) {
                var immediate: Bool?
                lock.lock()
                if let val = resolvedValue {
                    immediate = val
                } else {
                    continuation = cont
                }
                lock.unlock()
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }

            func resolve(_ value: Bool) {
                var cont: CheckedContinuation<Bool, Never>?
                lock.lock()
                if resolvedValue == nil {
                    resolvedValue = value
                    cont = continuation
                    continuation = nil
                }
                lock.unlock()
                cont?.resume(returning: value)
            }
        }

        let box = OneShotBox()
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { proc in
            box.resolve(proc.terminationStatus == 0)
        }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            return false
        }

        let timeoutTask = Task {
            try? await Task.sleep(for: .milliseconds(Int(max(50, timeoutSeconds * 1_000))))
            if !Task.isCancelled {
                box.resolve(process.isRunning || process.terminationStatus == 0)
            }
        }
        let result = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            box.arm(cont)
        }
        timeoutTask.cancel()
        return result
    }
    #endif
}
