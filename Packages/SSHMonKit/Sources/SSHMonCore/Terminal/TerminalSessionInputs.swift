import Foundation
import SwiftTerm

/// The writer owns raw input until the parser has determined the paste mode.
/// Only a fixed-size reservation ID ever reaches the dispatch queue.
enum TerminalSessionPendingInput: Sendable {
    case write(Data, TerminalInputKind)
    case paste(String)
    case key(TerminalKeyEvent)
    case mouse(TerminalMouseEvent)
    case focus(Bool)

    var byteCount: Int {
        switch self {
        case .write(let data, _): data.count
        case .paste(let text): text.utf8.count
        case .key(let key): max(1, key.text?.utf8.count ?? 0)
        case .mouse: 1
        case .focus: 1
        }
    }

    var encodesOnParserQueue: Bool {
        switch self {
        case .key, .mouse, .focus: return true
        case .write, .paste: return false
        }
    }
}

private extension TerminalKeyEvent {
    // Kitty can report these keys to the PTY without implying an input-follow intent.
    static let modifierKeys: Set<TerminalFunctionalKey> = [
        .leftShift, .rightShift, .leftControl, .rightControl, .leftAlt, .rightAlt,
        .leftSuper, .rightSuper, .leftHyper, .rightHyper, .leftMeta, .rightMeta,
        .isoLevel3Shift, .isoLevel5Shift, .capsLock, .numLock, .scrollLock
    ]

    var requestsFollow: Bool {
        guard eventType == .press || eventType == .repeatPress, !isComposing else { return false }
        guard case .functional(let key) = key else { return true }
        return !Self.modifierKeys.contains(key)
    }
}

enum TerminalInputSource: Sendable {
    case unbound
    case user(WriteAdmissionStamp)
    case delivery(TerminalDelivery)
}

typealias TerminalInputFollow = @MainActor @Sendable () -> Void

extension TerminalSessionCore {
    var inputSource: TerminalInputSource {
        hasStarted ? .user(publishedInputStamp) : .unbound
    }

    func inputFollow() -> TerminalInputFollow? {
        guard inputAppearance.scrollToBottomOnInput else { return nil }
        if let hasFractional = driver.platformCallbacks.hasFractionalScrollOffset {
            let scroll = stateGuard.scrollState
            if !scroll.isUserScrolling && scroll.topLine >= scroll.bottomLine && !hasFractional() {
                return nil
            }
        }
        return { [weak self, revision = scrollRevision] in
            guard let self, self.scrollRevision == revision, self.canRead,
                  !self.isDetaching, !self.isEnded, !self.driver.inputGate.isInputClosed,
                  self.inputAppearance.scrollToBottomOnInput else { return }
            self.applyScroll(.toBottom)
            self.driver.platformCallbacks.inputFollowRequested?()
        }
    }

    public func send(_ input: TerminalInput) {
        guard !isDetaching, !isEnded, !isRestoring, canAcceptDirectDriverSend,
              !state.isHistoryOnly, restorationMode != .historyOnly else { return }
        let data: Data
        switch input {
        case .key(let event):
            driver.enqueueInput(.key(event), source: inputSource, follow: event.requestsFollow ? inputFollow() : nil)
            return
        case .mouse(let event):
            driver.enqueueInput(.mouse(event), source: inputSource, follow: nil)
            return
        case .focus(let focused):
            driver.enqueueInput(.focus(focused), source: inputSource, follow: nil)
            return
        case .text(let text): data = Data(text.utf8)
        case .bytes(let raw):
            guard !raw.isEmpty else { return }
            driver.enqueueInput(.write(raw, TerminalSessionTextAndSearch.classifyUserInput(raw)), source: inputSource)
            return
        }
        guard !data.isEmpty else { return }
        driver.enqueueInput(.write(data, TerminalSessionTextAndSearch.classifyUserInput(data)),
                            source: inputSource, follow: inputFollow())
    }

    public func paste(_ text: String) {
        guard !text.isEmpty, !isDetaching, !isEnded, !isRestoring, canAcceptDirectDriverSend,
              !state.isHistoryOnly, restorationMode != .historyOnly else { return }
        driver.enqueueInput(.paste(text), source: inputSource, follow: inputFollow())
    }

    public func clearScrollback() {
        guard scope.isLive, !isDetaching, !isEnded, !isForgotten, !restoreRejected,
              !isRestoring, !state.isHistoryOnly, restorationMode != .historyOnly else { return }
        driver.clearScrollback()
    }

    public func resetTerminalModes() {
        guard scope.isLive, !isDetaching, !isEnded, !isForgotten, !restoreRejected,
              !isRestoring, !state.isHistoryOnly, restorationMode != .historyOnly else { return }
        driver.resetTerminalModes()
    }
}

extension TerminalSessionParserDriver {
    func enqueueInput(
        _ input: TerminalSessionPendingInput, source: TerminalInputSource, follow: TerminalInputFollow? = nil
    ) {
        guard let id = writer.writes.reserve(input, source: source) else { return }
        parserQueue.async { [weak self] in
            guard let self else { return }
            var encodedBytes: Data?
            switch self.writer.writes.commit(id, encode: { pending in
                let encoded = self.encodeInput(pending)
                encodedBytes = encoded?.0
                return encoded
            }) {
            case .notAccepted:
                return
            case .accepted(let kind):
                if case .focus = input {
                    // Terminal focus in/out reports never mutate the shell edit buffer.
                } else if let bytes = encodedBytes, !bytes.isEmpty,
                          bytes != Data([0x0D]), bytes != Data([0x0A]) {
                    self.ptyEditMutationGeneration &+= 1
                }
                if let kind {
                    self.dispatchUserInputAndSchedule(kind)
                }
                if let follow, !self.stateGuard.readContent({ $0.isCurrentBufferAlternate }) {
                    DispatchQueue.main.async { follow() }
                }
            }
        }
    }

    func encodeInput(_ input: TerminalSessionPendingInput) -> (Data, TerminalInputKind)? {
        switch input {
        case .write(let data, let kind):
            return (data, kind)
        case .key(let key):
            let data = stateGuard.readContent { Data($0.encode(key)) }
            guard !data.isEmpty else { return nil }
            return (data, TerminalSessionTextAndSearch.classifyUserInput(data))
        case .mouse(let mouse):
            let data = stateGuard.readContent { Data($0.encode(mouse)) }
            guard !data.isEmpty else { return nil }
            return (data, .typing)
        case .focus(let focused):
            let data = stateGuard.readContent { Data($0.encodeFocus(focused)) }
            guard !data.isEmpty else { return nil }
            return (data, .typing)
        case .paste(let text):
            let bracketed = stateGuard.readContent { $0.bracketedPasteMode }
            return TerminalSessionTextAndSearch.encodePastePayload(text, bracketedPasteMode: bracketed)
        }
    }

    func clearScrollback() {
        parserQueue.async { [weak self] in
            guard let self, !self.isDetaching, !self.isEnded,
                  !self.inputGate.isTerminated, !self.inputGate.isHistoryOnly,
                  self.checkpointController.scope.isLive else { return }
            self.stateGuard.clearScrollback()
            _ = self.stateGuard.drainEvents()
            self.state.scroll = self.stateGuard.scrollState
            self.checkpointController.markDirty(isEnded: self.isEnded)
            self.flushImmediately()
        }
    }

    func resetTerminalModes() {
        parserQueue.async { [weak self] in
            guard let self, !self.isDetaching, !self.isEnded,
                  !self.inputGate.isTerminated, !self.inputGate.isHistoryOnly,
                  self.checkpointController.scope.isLive else { return }
            self.stateGuard.resetModesPreservingHistory()
            self.hasUncommittedSyntheticOutput = false
            let events = self.stateGuard.drainEvents()
            if !events.isEmpty {
                self.processParseEvents(events, origin: .localResize, segmentShellGeneration: nil, consumedBytes: 0)
            }
            _ = self.stateGuard.applySemanticSummary(to: &self.state)
            self.syncDec2026Timer()
            self.state.scroll = self.stateGuard.scrollState
            self.checkpointController.markDirty(isEnded: self.isEnded)
            self.flushImmediately()
        }
    }

    private func dispatchUserInputAndSchedule(_ inputKind: TerminalInputKind) {
        let changed = probes.dispatchSignals([.userInput(inputKind)], into: &state)
        if allowLiveProbes && !isDisconnected && stateGuard.synchronizedOutputDeadline == nil {
            scheduleSettleProbeIfNeeded()
        }
        if changed { scheduleCoalescedPublish() }
    }
}
