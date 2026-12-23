import Foundation

/// Render-thread state of one surface. An attempt covers exactly the version captured
/// at submit. A later change is ready immediately, even while that attempt is in flight.
struct TerminalPresentationDemand {
    private enum Delivery {
        case submitted(UInt64)
        case confirmed
        case fatalError
    }

    private var requested: UInt64 = 0
    private var delivery: (version: UInt64, state: Delivery)? = (0, .confirmed)

    var isReady: Bool { delivery?.version != requested }
    var submissionID: UInt64? {
        guard case let .submitted(id) = delivery?.state else { return nil }
        return id
    }

    mutating func advance() { requested &+= 1 }
    mutating func submit(_ id: UInt64) { delivery = (requested, .submitted(id)) }
    mutating func acknowledge() { delivery?.state = .confirmed }
    mutating func retry() { delivery = nil }
    mutating func stopAfterFatalError() { delivery = (requested, .fatalError) }
}

extension TerminalSurfaceRenderFlags {
    /// Callbacks only publish receipts. A delayed result for a superseded submission
    /// cannot retire the newer version, change its retry budget or requeue old content.
    mutating func consumeReceipts(
        _ control: TerminalSurfaceMailbox.DrainedControl, scheduler: TerminalFrameScheduler,
        mailbox: TerminalSurfaceMailbox, diagnostics: TerminalRenderDiagnostics, at now: ContinuousClock.Instant
    ) {
        if control.completedSuccessID > lastProcessedCompletedSuccessID {
            lastProcessedCompletedSuccessID = control.completedSuccessID
            scheduler.markCompletionSucceeded()
        }
        guard let id = demand.submissionID else { return }
        if control.acknowledgedID == id {
            demand.acknowledge()
            if !demand.isReady {
                needsEffectiveContentMark = false
                pendingBlinkOnly = false
            }
            scheduler.noteLatestSubmissionPresented()
        } else if control.asyncFailureID == id {
            demand.retry()
            diagnostics.recordRetryAttempt()
            scheduler.recordTransientFailure(at: now)
        } else if control.droppedID == id {
            demand.retry()
            scheduler.recordDroppedPresentation(at: now)
        } else if scheduler.consumeExpiredPresentationWatchdog(at: now) {
            if mailbox.hasActiveGPUWork {
                scheduler.armPresentationWatchdog(at: now)
                return
            }
            mailbox.recordMissingPresentation(upToSubmissionID: id, now: now, diagnostics: diagnostics)
            demand.retry()
            scheduler.recordDroppedPresentation(at: now)
        }
    }
}
