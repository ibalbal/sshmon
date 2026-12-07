import Foundation
import SSHMonCore

/// Review prose must remain one paste. A terminal without bracketed paste would execute
/// embedded newlines, so leave delivery pending until the receiving application enables it.
@MainActor
enum WorkbenchReviewPaste {
    @discardableResult
    static func deliver(_ raw: String, to terminal: SSHShellView) -> Bool {
        let safe = DiffAgentNoteFormatter.sanitizeForTerminal(raw, allowNewlines: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard terminal.acceptsShellInput, !safe.isEmpty else { return false }
        guard !safe.contains(where: { $0.isNewline }) || terminal.getTerminal().bracketedPasteMode else { return false }
        terminal.sendPasteTextDirectly(safe)
        return true
    }
}
