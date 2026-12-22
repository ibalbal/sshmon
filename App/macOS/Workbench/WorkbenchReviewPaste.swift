import Foundation
import SSHMonCore

/// Targeted review prose delivery routed through `MacTerminalPastePipeline` (`driver.deliver(_:to:)`,
/// P2-00 §13.6.2). Review prose never broadcasts to sibling split panes, strips ANSI/breakout escapes,
/// stays bound to the caller-captured `TerminalWriteTarget`, and requires bracketed paste for multiline text.
@MainActor
enum WorkbenchReviewPaste {
    nonisolated static func sanitize(_ raw: String) -> String {
        let formatted = DiffAgentNoteFormatter.sanitizeForTerminal(raw, allowNewlines: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return MacTerminalPastePipeline.sanitize(formatted)
    }

    @discardableResult
    static func deliver(
        _ raw: String,
        to driver: any MacTerminalSessionDriver,
        target: TerminalWriteTarget
    ) async -> TerminalDeliveryResult {
        let prepared = sanitize(raw)
        let outcome = await MacTerminalPastePipeline.submit(
            prepared,
            to: driver,
            target: target,
            confirmation: .confirmed(requireBracketedForMultiline: true)
        )
        switch outcome {
        case .delivered(let result):
            return result
        case .confirmationRequired:
            return .rejected(.bracketedPasteRequired)
        }
    }
}
