import AppKit
import Foundation
import SSHMonCore

extension SFTPExternalEditManager {
    // MARK: - Line-Aware Editor Launching (Cursor / VS Code / Zed / Sublime Text / Windsurf / Xcode / Antigravity)

    enum EditorCLIInvocationStyle: Equatable, Sendable {
        /// `<path>:<line>[:<column>]` (Zed, Sublime Text)
        case positionalPathWithLine
        /// `--goto <path>:<line>[:<column>]` (Cursor, VS Code, Windsurf, Antigravity `agy`)
        case gotoFlag
        /// `--line <line> <path>` (Xcode `xed`)
        case xedLineFlag
    }

    struct KnownCodeEditorDescriptor: Equatable, Sendable {
        let bundleIdentifier: String
        let cliRelativePath: String
        let fallbackCLIPaths: [String]
        let cliStyle: EditorCLIInvocationStyle
        let urlScheme: String?

        var usesGotoFlag: Bool { cliStyle == .gotoFlag }

        init(
            bundleIdentifier: String,
            cliRelativePath: String,
            fallbackCLIPaths: [String] = [],
            cliStyle: EditorCLIInvocationStyle,
            urlScheme: String?
        ) {
            self.bundleIdentifier = bundleIdentifier
            self.cliRelativePath = cliRelativePath
            self.fallbackCLIPaths = fallbackCLIPaths
            self.cliStyle = cliStyle
            self.urlScheme = urlScheme
        }
    }

    static let xcodeBundleIdentifier = "com.apple.dt.Xcode"
    static let antigravityBundleIdentifier = "com.google.antigravity"

    static var knownCodeEditors: [KnownCodeEditorDescriptor] {
        let home = NSHomeDirectory()
        return [
            KnownCodeEditorDescriptor(
                bundleIdentifier: "com.todesktop.230313mzl4w4u92", // Cursor
                cliRelativePath: "Contents/Resources/app/bin/cursor",
                cliStyle: .gotoFlag,
                urlScheme: "cursor"
            ),
            KnownCodeEditorDescriptor(
                bundleIdentifier: "com.microsoft.VSCode",
                cliRelativePath: "Contents/Resources/app/bin/code",
                cliStyle: .gotoFlag,
                urlScheme: "vscode"
            ),
            KnownCodeEditorDescriptor(
                bundleIdentifier: "com.microsoft.VSCodeInsiders",
                cliRelativePath: "Contents/Resources/app/bin/code-insiders",
                cliStyle: .gotoFlag,
                urlScheme: "vscode-insiders"
            ),
            KnownCodeEditorDescriptor(
                bundleIdentifier: antigravityBundleIdentifier, // Antigravity (`agy --goto <path>:<n>`)
                cliRelativePath: "Contents/Resources/app/bin/agy",
                fallbackCLIPaths: [
                    "\(home)/.local/bin/agy",
                    "/opt/homebrew/bin/agy",
                    "/usr/local/bin/agy"
                ],
                cliStyle: .gotoFlag,
                urlScheme: "antigravity"
            ),
            KnownCodeEditorDescriptor(
                bundleIdentifier: "dev.zed.Zed",
                cliRelativePath: "Contents/MacOS/cli",
                cliStyle: .positionalPathWithLine,
                urlScheme: "zed"
            ),
            KnownCodeEditorDescriptor(
                bundleIdentifier: "com.exafunction.windsurf",
                cliRelativePath: "Contents/Resources/app/bin/windsurf",
                cliStyle: .gotoFlag,
                urlScheme: "windsurf"
            ),
            KnownCodeEditorDescriptor(
                bundleIdentifier: "com.sublimetext.4",
                cliRelativePath: "Contents/SharedSupport/bin/subl",
                cliStyle: .positionalPathWithLine,
                urlScheme: nil
            ),
            KnownCodeEditorDescriptor(
                bundleIdentifier: xcodeBundleIdentifier, // Xcode (`xed --line <n> <path>`)
                cliRelativePath: "Contents/Developer/usr/bin/xed",
                fallbackCLIPaths: ["/usr/bin/xed"],
                cliStyle: .xedLineFlag,
                urlScheme: nil
            )
        ]
    }

    static func descriptor(forBundleIdentifier bundleIdentifier: String) -> KnownCodeEditorDescriptor? {
        knownCodeEditors.first { $0.bundleIdentifier == bundleIdentifier }
    }

    static func formatLineTargetArgument(path: String, location: SFTPEditorJumpLocation) -> String {
        guard let line = location.line, line > 0 else { return path }
        if let col = location.column, col > 0 {
            return "\(path):\(line):\(col)"
        }
        return "\(path):\(line)"
    }

    /// Normalizes a local file path to a standardized absolute path starting with `/`
    /// (preventing leading-`-` option injection), rejecting empty or NUL-bearing strings.
    static func normalizedAbsoluteFilePath(_ filePath: String) -> String? {
        guard !filePath.isEmpty, !filePath.contains("\0") else { return nil }
        let standardized = URL(fileURLWithPath: filePath).standardizedFileURL.path
        guard standardized.hasPrefix("/"), !standardized.contains("\0") else { return nil }
        return standardized
    }

    /// Builds direct `Process.arguments` argv array (zero shell interpolation, no option injection).
    /// Returns an empty array if `filePath` is empty or contains NUL bytes.
    static func buildCLIArguments(
        for descriptor: KnownCodeEditorDescriptor,
        filePath: String,
        location: SFTPEditorJumpLocation
    ) -> [String] {
        guard let safePath = normalizedAbsoluteFilePath(filePath) else { return [] }
        switch descriptor.cliStyle {
        case .positionalPathWithLine:
            return [formatLineTargetArgument(path: safePath, location: location)]
        case .gotoFlag:
            return ["--goto", formatLineTargetArgument(path: safePath, location: location)]
        case .xedLineFlag:
            guard let line = location.line, line > 0 else { return [safePath] }
            return ["--line", String(line), safePath]
        }
    }

    /// Resolves the executable path inside `applicationURL` first, falling back to fixed trusted CLI paths.
    static func resolveCLIExecutableURL(
        for descriptor: KnownCodeEditorDescriptor,
        applicationURL: URL,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        let bundled = applicationURL.appendingPathComponent(descriptor.cliRelativePath)
        if isExecutable(bundled.path) {
            return bundled
        }
        for path in descriptor.fallbackCLIPaths where isExecutable(path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private static var allowedDeepLinkSchemes: Set<String> {
        Set(knownCodeEditors.compactMap { $0.urlScheme?.lowercased() })
    }

    static func buildEditorDeepLinkURL(scheme: String, filePath: String, location: SFTPEditorJumpLocation) -> URL? {
        let normalizedScheme = scheme.lowercased()
        guard allowedDeepLinkSchemes.contains(normalizedScheme),
              let line = location.line, line > 0,
              !filePath.isEmpty,
              !filePath.contains("\0"),
              filePath.hasPrefix("/"),
              !filePath.hasPrefix("//") else {
            return nil
        }
        let pathComponents = filePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !pathComponents.contains("..") else { return nil }

        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#:")
        guard let encodedPath = filePath.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        let suffix = location.column.map { ":\(line):\($0)" } ?? ":\(line)"
        return URL(string: "\(normalizedScheme)://file\(encodedPath)\(suffix)")
    }

    static func openInCodeEditorAtLine(
        fileURL: URL,
        applicationURL: URL?,
        location: SFTPEditorJumpLocation
    ) async throws {
        guard fileURL.isFileURL else {
            throw SFTPError.localFileError("仅支持在外部编辑器中打开本地文件。")
        }
        guard location.hasLineTarget else {
            try await defaultOpenInApplication(fileURL: fileURL, applicationURL: applicationURL)
            return
        }

        let canonicalPath = fileURL.standardizedFileURL.path
        guard canonicalPath.hasPrefix("/"), !canonicalPath.contains("\0") else {
            throw SFTPError.localFileError("无效的本地文件路径。")
        }
        let targetAppURL = applicationURL
            ?? resolvePreferredCodeEditorAppURL(for: fileURL)

        if let targetAppURL,
           let bundleID = Bundle(url: targetAppURL)?.bundleIdentifier,
           let descriptor = descriptor(forBundleIdentifier: bundleID) {
            #if !SSHMON_MAS
            if let cliURL = resolveCLIExecutableURL(for: descriptor, applicationURL: targetAppURL) {
                let args = buildCLIArguments(for: descriptor, filePath: canonicalPath, location: location)
                if !args.isEmpty {
                    let launched = await runEditorCLI(executableURL: cliURL, arguments: args)
                    if launched {
                        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                            running.activate()
                        }
                        return
                    }
                }
            }
            #endif
            if let scheme = descriptor.urlScheme,
               let deepLink = buildEditorDeepLinkURL(scheme: scheme, filePath: canonicalPath, location: location),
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
