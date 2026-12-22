import Foundation
import os
import SSHMonCore
import SwiftTerm

private let pastePipelineLogger = Logger(subsystem: "com.airtty.sshmon", category: "TerminalPaste")

/// Target-bound multiline or breakout paste payload staged for user confirmation.
/// Captures `driver.writeTarget` for primary and every active broadcast sibling pane at paste
/// initiation so confirming after a shell replacement, demotion, disconnect, or pane rebind
/// rejects instead of writing to the wrong process.
struct PendingTerminalPaste: Equatable, Sendable {
    let text: String
    let target: TerminalWriteTarget
    let broadcastTargets: [TerminalWriteTarget]
    let lineCount: Int
    let preview: String

    init(
        text: String,
        target: TerminalWriteTarget,
        broadcastTargets: [TerminalWriteTarget] = [],
        lineCount: Int,
        preview: String
    ) {
        self.text = text
        self.target = target
        self.broadcastTargets = broadcastTargets
        self.lineCount = lineCount
        self.preview = preview
    }
}

/// Snapshot of a broadcast sibling pane paired with its `TerminalWriteTarget`, captured atomically
/// at user action or confirmation popup time before any async delivery begins.
@MainActor
struct CapturedBroadcastPasteTarget {
    let shell: SSHShellView
    let driver: any MacTerminalSessionDriver
    let target: TerminalWriteTarget
}

/// User-facing paste entry mode routed through `MacTerminalPastePipeline`.
enum MacTerminalPasteMode: Equatable, Sendable {
    /// Standard user paste (⌘V, Menu Paste, Drag & Drop, Delegate `.paste`):
    /// respects `confirmMultilinePasteEnabled` and fails closed if confirmation UI is absent.
    case interactive
    /// Explicit user bypass ("直接粘贴（跳过多行确认）"): skips confirmation prompt while
    /// still sanitizing and binding `driver.writeTarget`.
    case directBypass
    /// User accepted a previously staged target-bound `PendingTerminalPaste`.
    case confirmPending(PendingTerminalPaste)
}

/// Confirmation policy evaluated by `MacTerminalPastePipeline`.
enum MacTerminalPasteConfirmation {
    case interactive(
        confirmMultiline: Bool,
        stage: ((PendingTerminalPaste) -> Void)?
    )
    case confirmed(requireBracketedForMultiline: Bool)
}

/// Synchronous pre-delivery resolution produced by `MacTerminalPastePipeline.prepare(...)`.
enum MacTerminalPasteResolution: Equatable, Sendable {
    case ready(sanitized: String, target: TerminalWriteTarget, requireBracketedForMultiline: Bool)
    case confirmationRequired(PendingTerminalPaste)
    case rejected(TerminalDeliveryRejection)
}

/// Final outcome returned by `MacTerminalPastePipeline.submit(...)` and `SSHShellView.submitPaste(...)`.
enum MacTerminalPasteOutcome: Equatable, Sendable {
    case delivered(TerminalDeliveryResult)
    case confirmationRequired(PendingTerminalPaste)
}

/// Single unified paste pipeline shared by ⌘V, Context Menu Paste, Direct Paste, Drag & Drop,
/// `MacTerminalViewEventDelegate.paste`, Confirmed Multiline Paste, and `WorkbenchReviewPaste`:
/// sanitize → bind `TerminalWriteTarget` → evaluate multiline/breakout confirmation (fail-closed)
/// → deliver via `driver.deliver(.paste(...), to: boundTarget)`.
@MainActor
enum MacTerminalPastePipeline {
    nonisolated static func sanitize(_ raw: String) -> String {
        MacTerminalEventMapper.sanitizePastedText(raw)
    }

    nonisolated static func requiresConfirmation(raw: String, sanitized: String) -> Bool {
        raw.contains("\u{1b}[200~")
            || raw.contains("\u{1b}[201~")
            || raw.contains("\u{009b}200~")
            || raw.contains("\u{009b}201~")
            || sanitized.contains("\n")
            || sanitized.contains("\r")
    }

    static func makePendingPaste(
        sanitized: String,
        target: TerminalWriteTarget,
        broadcastTargets: [TerminalWriteTarget] = []
    ) -> PendingTerminalPaste {
        let lines = sanitized
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        let nonEmpty = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let count = max(1, nonEmpty.count)
        let preview = String(cleanLabel(nonEmpty.prefix(2).joined(separator: "  ↵  ")).prefix(120))
        return PendingTerminalPaste(
            text: sanitized,
            target: target,
            broadcastTargets: broadcastTargets,
            lineCount: count,
            preview: preview
        )
    }

    /// Synchronously sanitizes `raw`, binds `TerminalWriteTarget`, and checks multiline confirmation
    /// before any async hop so shell replacement cannot steal a staged paste.
    static func prepare(
        _ raw: String,
        driver: any MacTerminalSessionDriver,
        target explicitTarget: TerminalWriteTarget? = nil,
        broadcastTargets: [TerminalWriteTarget] = [],
        confirmation: MacTerminalPasteConfirmation
    ) -> MacTerminalPasteResolution {
        guard !raw.isEmpty else { return .rejected(.empty) }
        let sanitized = sanitize(raw)
        guard !sanitized.isEmpty else { return .rejected(.empty) }
        guard let boundTarget = explicitTarget ?? driver.writeTarget else {
            return .rejected(.notWritable)
        }

        switch confirmation {
        case .interactive(let confirmMultiline, let stage):
            if confirmMultiline && requiresConfirmation(raw: raw, sanitized: sanitized) {
                let pending = makePendingPaste(
                    sanitized: sanitized,
                    target: boundTarget,
                    broadcastTargets: broadcastTargets
                )
                // Fail-closed: when no confirmation presenter is attached, never send directly.
                stage?(pending)
                return .confirmationRequired(pending)
            }
            return .ready(sanitized: sanitized, target: boundTarget, requireBracketedForMultiline: false)

        case .confirmed(let requireBracketed):
            return .ready(
                sanitized: sanitized,
                target: boundTarget,
                requireBracketedForMultiline: requireBracketed
            )
        }
    }

    static func execute(
        sanitized: String,
        target: TerminalWriteTarget,
        requireBracketedForMultiline: Bool,
        on driver: any MacTerminalSessionDriver
    ) async -> TerminalDeliveryResult {
        await driver.deliver(
            .paste(sanitized, requireBracketedForMultiline: requireBracketedForMultiline),
            to: target
        )
    }

    @discardableResult
    static func submit(
        _ raw: String,
        to driver: any MacTerminalSessionDriver,
        target explicitTarget: TerminalWriteTarget? = nil,
        confirmation: MacTerminalPasteConfirmation
    ) async -> MacTerminalPasteOutcome {
        switch prepare(raw, driver: driver, target: explicitTarget, confirmation: confirmation) {
        case .rejected(let reason):
            return .delivered(.rejected(reason))
        case .confirmationRequired(let pending):
            return .confirmationRequired(pending)
        case .ready(let sanitized, let boundTarget, let requireBracketed):
            let result = await execute(
                sanitized: sanitized,
                target: boundTarget,
                requireBracketedForMultiline: requireBracketed,
                on: driver
            )
            return .delivered(result)
        }
    }

    static func failureMessage(for result: TerminalDeliveryResult) -> String {
        let tr: (String) -> String = { AppLanguageStore.shared.tr($0) }
        switch result {
        case .written:
            return ""
        case .rejected(let reason):
            switch reason {
            case .staleGeneration:
                return tr("粘贴未发送：终端进程已变更，请重新粘贴")
            case .wrongSession:
                return tr("粘贴未发送：目标会话已切换")
            case .notAttached:
                return tr("粘贴未发送：终端连接已断开")
            case .notWritable:
                return tr("粘贴未发送：当前会话不可写入")
            case .bracketedPasteRequired:
                return tr("粘贴未发送：当前终端未开启括号粘贴模式")
            case .queueFull:
                return tr("粘贴未发送：输入缓冲区已满，请稍后重试")
            case .closed:
                return tr("粘贴未发送：终端会话已关闭")
            case .notSent:
                return tr("粘贴未发送：请确认后重试")
            case .empty:
                return tr("粘贴内容为空")
            }
        case .indeterminate(let error):
            pastePipelineLogger.error("Indeterminate terminal paste delivery: \(error.message, privacy: .public)")
            return AppLanguageStore.shared.trFormat("粘贴发送状态未知：%@", error.message)
        }
    }
}
