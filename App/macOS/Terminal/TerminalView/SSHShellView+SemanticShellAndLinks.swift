import AppKit
import Foundation
import SwiftTerm

extension SSHShellView {
    // MARK: - OSC 133 Prompt Navigation, Command Output Extraction & Sticky Banner

    @discardableResult
    func jumpToPreviousCommandPrompt() -> Bool {
        guard !isAlternateScreen else { return false }
        scrollAccumulator.reset()
        let moved = scrollToPreviousCommandPrompt()
        if moved {
            subRowPixelOffset = 0
            showScrollIndicator()
            fadeScrollIndicator()
            notifyViewport()
            (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
            semanticCommandStateChangedHandler?()
        }
        return moved
    }

    @discardableResult
    func jumpToNextCommandPrompt() -> Bool {
        guard !isAlternateScreen else { return false }
        scrollAccumulator.reset()
        let moved = scrollToNextCommandPrompt()
        if moved {
            subRowPixelOffset = 0
            showScrollIndicator()
            fadeScrollIndicator()
            notifyViewport()
            (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
            semanticCommandStateChangedHandler?()
            return true
        }
        if scrollbackDistance > 0 {
            returnToLatest()
            (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
            semanticCommandStateChangedHandler?()
            return true
        }
        return false
    }

    func jumpToBufferRow(_ targetBufferRow: Int) {
        guard !isAlternateScreen else { return }
        let term = getTerminal()
        let currentDisp = term.getTopVisibleRow()
        let yBase = max(currentDisp, currentDisp + scrollbackDistance)
        let clampedTarget = max(0, min(targetBufferRow, yBase))
        scrollAccumulator.reset()
        let delta = currentDisp - clampedTarget
        if delta > 0 {
            scrollUp(lines: delta)
        } else if delta < 0 {
            scrollDown(lines: -delta)
        }
        subRowPixelOffset = 0
        showScrollIndicator()
        fadeScrollIndicator()
        notifyViewport()
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
        semanticCommandStateChangedHandler?()
    }

    @discardableResult
    func copyLastCommandOutput(includeCommand: Bool = false) -> Bool {
        guard let extracted = extractLastCommandOutput(includeCommand: includeCommand)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\r\n")),
              !extracted.isEmpty else {
            return false
        }
        clipboard.clearContents()
        clipboard.setString(extracted, forType: .string)
        clipboardCopiedFeedback?()
        return true
    }

    @discardableResult
    func copyCommandBlockOutput(_ block: SemanticCommandBlock, includeCommand: Bool = false) -> Bool {
        let extracted = getTerminal()
            .extractCommandOutput(for: block, includeCommand: includeCommand)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        guard !extracted.isEmpty else { return false }
        clipboard.clearContents()
        clipboard.setString(extracted, forType: .string)
        clipboardCopiedFeedback?()
        return true
    }

    func semanticCommandBlock(at event: NSEvent) -> SemanticCommandBlock? {
        guard !isAlternateScreen, bounds.width > 0, bounds.height > 0 else { return nil }
        let term = getTerminal()
        guard term.cols > 0, term.rows > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let rowH = max(1, rowHeight)
        let screenRow = Int(floor(((bounds.height - point.y) + subRowPixelOffset) / rowH))
        let yDisp = term.getTopVisibleRow()
        let bufferRow = max(0, screenRow + yDisp)
        return semanticCommandBlock(atBufferRow: bufferRow)
    }

    func resolveStickyCommandBanner() -> SSHTerminalSession.StickyCommandBanner? {
        guard !isAlternateScreen else { return nil }
        let term = getTerminal()
        let blocks = term.semanticCommandBlocks
        guard !blocks.isEmpty else { return nil }
        let yDisp = term.getTopVisibleRow()
        guard let covering = blocks.last(where: { block in
            guard block.promptStartRow < yDisp else { return false }
            if block.phase == .running { return true }
            return block.fullRowRange.upperBound >= yDisp
        }) else {
            return nil
        }
        if scrollbackDistance == 0 && covering.phase != SemanticCommandPhase.running {
            return nil
        }

        let rawCommand = (covering.commandText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let commandTitle: String
        if !rawCommand.isEmpty {
            commandTitle = String(cleanLabel(rawCommand).prefix(72))
        } else {
            let fullWithCmd = term.extractCommandOutput(for: covering, includeCommand: true)
            let firstLine = fullWithCmd.components(separatedBy: .newlines).first ?? ""
            let extracted = TerminalTitleResolver.extractCommandAfterPrompt(fromEchoedRow: firstLine) ?? firstLine
            let cleaned = cleanLabel(extracted).trimmingCharacters(in: .whitespacesAndNewlines)
            commandTitle = cleaned.isEmpty ? "命令输出" : String(cleaned.prefix(72))
        }

        let durationStr = (covering.duration ?? covering.liveDuration())
            .flatMap(SemanticCommandGutterView.formatDuration)
        return SSHTerminalSession.StickyCommandBanner(
            blockID: covering.id,
            commandText: commandTitle,
            isRunning: covering.phase == SemanticCommandPhase.running,
            exitCode: covering.exitCode,
            durationText: durationStr,
            promptBufferRow: covering.promptStartRow
        )
    }

    // MARK: - Semantic Link Classification & Activation Bridge

    func resolveSemanticLinkHit(at event: NSEvent) -> SemanticLinkHit? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        return semanticLinkHit(
            at: event,
            mode: .explicitAndImplicit,
            currentDirectory: currentDirectoryProvider?()
        )
    }

    func handleSemanticLinkActivation(
        hit: SemanticLinkHit,
        rawLink: String,
        params: [String: String]
    ) {
        if let semanticLinkOpened, semanticLinkOpened(hit, rawLink, params) {
            return
        }
        switch hit {
        case .web(let url), .localhost(let url, _):
            browserOpener(url)
        case .file:
            break
        }
    }
}
