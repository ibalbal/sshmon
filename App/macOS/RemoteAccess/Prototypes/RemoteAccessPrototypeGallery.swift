import Foundation
import Observation
import SwiftUI

// MARK: - Unified Monotonic Clock & Async Simulated Responder

/// Single clock source shared across SwiftUI prototype views and tests.
/// Snapshots use `.fixed(...)`; interactive previews use `.live(...)` backed by `ContinuousClock`
/// (or an injectable monotonic elapsed provider in deterministic tests) so `sampleNow()` always
/// reflects real elapsed time even if UI refresh ticks pause.
@Observable
final class RemoteAccessPrototypeClockSource {
    private let anchorDate: Date
    private let elapsedProvider: @Sendable () -> TimeInterval
    private var manualOffset: TimeInterval = 0
    var observedNow: Date
    let isLive: Bool

    init(
        anchorDate: Date = RemoteAccessPrototypeClock.referenceNow,
        isLive: Bool = false,
        elapsedProvider: @escaping @Sendable () -> TimeInterval = { 0 }
    ) {
        self.anchorDate = anchorDate
        self.isLive = isLive
        self.elapsedProvider = elapsedProvider
        self.observedNow = anchorDate.addingTimeInterval(elapsedProvider())
    }

    static func fixed(_ date: Date = RemoteAccessPrototypeClock.referenceNow) -> RemoteAccessPrototypeClockSource {
        RemoteAccessPrototypeClockSource(anchorDate: date, isLive: false, elapsedProvider: { 0 })
    }

    static func live(
        startingAt date: Date = RemoteAccessPrototypeClock.referenceNow,
        elapsedProvider: (@Sendable () -> TimeInterval)? = nil
    ) -> RemoteAccessPrototypeClockSource {
        let provider: @Sendable () -> TimeInterval
        if let elapsedProvider {
            provider = elapsedProvider
        } else {
            let startedAt = ContinuousClock.now
            provider = {
                let d = startedAt.duration(to: ContinuousClock.now)
                return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
            }
        }
        return RemoteAccessPrototypeClockSource(anchorDate: date, isLive: true, elapsedProvider: provider)
    }

    var now: Date { observedNow }

    @discardableResult
    func sampleNow() -> Date {
        let latest = anchorDate.addingTimeInterval(elapsedProvider() + manualOffset)
        if latest != observedNow { observedNow = latest }
        return latest
    }

    func refresh() { _ = sampleNow() }

    func advance(by seconds: TimeInterval) {
        manualOffset += seconds
        refresh()
    }
}

enum RemoteAccessRetryOutcome: Equatable, Sendable {
    case stillUnavailable
    case hostUnlockedConnected
}

/// Unified async simulated responder consumed identically by SwiftUI button taps and async tests.
struct RemoteAccessPrototypeResponder: Sendable {
    let serverPlanVersionForSubmission: @Sendable (String) -> String
    let performRetry: @Sendable (String, Int) async throws -> RemoteAccessRetryOutcome
    let performDisconnect: @Sendable (String, Int) async throws -> Bool

    static func interactiveDefault(delayNanoseconds: UInt64 = 250_000_000) -> Self {
        Self(
            serverPlanVersionForSubmission: { submitted in
                submitted == "pv-9f4e2a8c" ? "pv-a1c309b1" : submitted
            },
            performRetry: { _, attempt in
                if delayNanoseconds > 0 { try await Task.sleep(nanoseconds: delayNanoseconds) }
                return attempt >= 3 ? .hostUnlockedConnected : .stillUnavailable
            },
            performDisconnect: { accessID, attempt in
                if delayNanoseconds > 0 { try await Task.sleep(nanoseconds: delayNanoseconds) }
                if accessID == "ax-7c1d998877665544" && attempt == 1 { return false }
                return true
            }
        )
    }
}

// MARK: - Single-Owner Scene Runtime Controller

@Observable
final class RemoteAccessPrototypeSceneController {
    let scene: RemoteAccessPrototypeScene
    let clock: RemoteAccessPrototypeClockSource
    let responder: RemoteAccessPrototypeResponder
    let confirmationBus: RemoteAccessConfirmationBus

    let confirmationQueue: RemoteAccessConfirmationQueueState
    let clientPendingRequest: RemoteAccessClientPendingRequestState
    let interactionUnavailable: RemoteAccessInteractionUnavailableState
    let revocationItems: [RemoteAccessShareRevocationItem]
    let deviceRemoval: RemoteAccessDeviceRemovalState
    let metricsOnboarding: RemoteAccessMetricsOnboardingState
    let menuBarRoster: RemoteAccessMenuBarRosterState

    init(
        scene: RemoteAccessPrototypeScene,
        clock: RemoteAccessPrototypeClockSource = .fixed(),
        responder: RemoteAccessPrototypeResponder = .interactiveDefault()
    ) {
        self.scene = scene
        self.clock = clock
        self.responder = responder

        let anchor = clock.now
        let bus = RemoteAccessConfirmationBus()
        self.confirmationBus = bus
        switch scene {
        case .confirmationGuest:
            self.confirmationQueue = .previewGuestShare(clock: clock)
            self.clientPendingRequest = RemoteAccessClientPendingRequestState(
                request: .guestSingleSession(createdAtAnchor: anchor),
                clock: clock,
                eventBus: bus
            )
        default:
            self.confirmationQueue = .previewOwnDevice(clock: clock)
            self.clientPendingRequest = RemoteAccessClientPendingRequestState(
                request: .ownDevice(createdAtAnchor: anchor),
                clock: clock,
                eventBus: bus
            )
        }
        self.confirmationQueue.eventBus = bus
        bus.hostQueue = self.confirmationQueue
        bus.client = self.clientPendingRequest

        self.interactionUnavailable = RemoteAccessInteractionUnavailableState(responder: responder)
        self.revocationItems = RemoteAccessShareRevocationItem.previewItems(anchorNow: anchor)

        let initialRemoval = RemoteAccessRemovalPlanTarget.initialOffline()
        let removalPhase: RemoteAccessDeviceRemovalState.Phase = scene == .deviceRemovalChanged
            ? .impactChanged(stalePlanVersion: initialRemoval.planVersion)
            : .preflight
        self.deviceRemoval = RemoteAccessDeviceRemovalState(
            target: initialRemoval,
            phase: removalPhase,
            responder: responder,
            refreshedTarget: .refreshedAfterImpactChange()
        )

        self.metricsOnboarding = RemoteAccessMetricsOnboardingState()
        self.menuBarRoster = RemoteAccessMenuBarRosterState(
            entries: RemoteAccessActiveEntry.previewRoster(anchorNow: anchor),
            clock: clock,
            responder: responder
        )
    }

    /// Re-samples real elapsed time from `clock` (UI timer refresh path) and syncs deadline state machines.
    func refreshClock() {
        clock.refresh()
        confirmationQueue.syncClock()
        clientPendingRequest.syncClock()
    }

    /// Advances a deterministic `.fixed()` clock and synchronizes deadline state machines.
    func tickClock(by seconds: TimeInterval = 1) {
        clock.advance(by: seconds)
        confirmationQueue.syncClock()
        clientPendingRequest.syncClock()
    }
}

/// Root ACC-00-H prototype container rendering all 6 required remote-access surfaces
/// across macOS and iPhone frames. Snapshots inject `.fixed()`; interactive previews run `.live()`.
struct RemoteAccessPrototypeRoot: View {
    @State private var controller: RemoteAccessPrototypeSceneController
    let platform: RemoteAccessPlatformStyle
    let locale: RemoteAccessPrototypeLocale

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(
        scene: RemoteAccessPrototypeScene,
        platform: RemoteAccessPlatformStyle = .macOS,
        locale: RemoteAccessPrototypeLocale = .zhHans,
        clock: RemoteAccessPrototypeClockSource = .fixed(),
        responder: RemoteAccessPrototypeResponder = .interactiveDefault()
    ) {
        _controller = State(initialValue: RemoteAccessPrototypeSceneController(
            scene: scene,
            clock: clock,
            responder: responder
        ))
        self.platform = platform
        self.locale = locale
    }

    init(
        controller: RemoteAccessPrototypeSceneController,
        platform: RemoteAccessPlatformStyle = .macOS,
        locale: RemoteAccessPrototypeLocale = .zhHans
    ) {
        _controller = State(initialValue: controller)
        self.platform = platform
        self.locale = locale
    }

    private var copy: RemoteAccessPrototypeCopy {
        RemoteAccessPrototypeCopy(locale: locale)
    }

    var body: some View {
        Group {
            switch platform {
            case .macOS: macContainer
            case .iPhone: iPhoneContainer
            }
        }
        .task(id: controller.clock.isLive) {
            guard controller.clock.isLive else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                controller.refreshClock()
            }
        }
    }

    @ViewBuilder
    private var macContainer: some View {
        if controller.scene == .menuBarRoster {
            RemoteAccessMenuBarRosterView(state: controller.menuBarRoster, platform: .macOS, copy: copy)
        } else {
            ZStack {
                RemoteAccessPalette.windowCanvas(scheme)
                VStack(spacing: 0) {
                    macChromeBar
                    ScrollView {
                        sceneView.padding(24).frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }

    private var macChromeBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle().fill(Color.primary.opacity(0.18)).frame(width: 10, height: 10)
                Circle().fill(Color.primary.opacity(0.18)).frame(width: 10, height: 10)
                Circle().fill(Color.primary.opacity(0.18)).frame(width: 10, height: 10)
            }
            .accessibilityHidden(true)

            Text(verbatim: "AirTTY · \(sceneHeaderTitle)")
                .remoteAccessFont(.subheadline, weight: .semibold, platform: .macOS)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 34)
        .background(RemoteAccessPalette.menuBar(scheme))
        .overlay(alignment: .bottom) {
            RemoteAccessPalette.divider(scheme, contrast: contrast).frame(height: 1)
        }
    }

    /// Realistic iPhone viewport shell (`393 × 852` pt) where large AX2 text scrolls vertically
    /// inside `ScrollView` with zero horizontal clipping.
    private var iPhoneContainer: some View {
        VStack(spacing: 0) {
            HStack {
                Text(verbatim: "10:18")
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                Spacer()
                HStack(spacing: 5) {
                    Image(systemName: "wifi")
                    Image(systemName: "battery.100")
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 6)
            .accessibilityHidden(true)

            HStack {
                Text(verbatim: sceneHeaderTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .overlay(alignment: .bottom) {
                RemoteAccessPalette.divider(scheme, contrast: contrast).frame(height: 1)
            }

            ScrollView(.vertical, showsIndicators: true) {
                sceneView.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(RemoteAccessPalette.windowCanvas(scheme))
    }

    @ViewBuilder
    private var sceneView: some View {
        switch controller.scene {
        case .confirmationOwn, .confirmationGuest:
            if platform == .macOS {
                RemoteAccessConfirmationModalView(queue: controller.confirmationQueue, platform: .macOS, copy: copy)
            } else {
                RemoteAccessClientPendingConfirmationView(state: controller.clientPendingRequest, platform: .iPhone, copy: copy)
            }
        case .interactionUnavailable:
            RemoteAccessInteractionUnavailableView(state: controller.interactionUnavailable, platform: platform, copy: copy)
        case .shareRevocation:
            RemoteAccessShareRevocationView(items: controller.revocationItems, clock: controller.clock, platform: platform, copy: copy)
        case .deviceRemoval, .deviceRemovalChanged:
            RemoteAccessDeviceRemovalView(state: controller.deviceRemoval, platform: platform, copy: copy)
        case .metricsOnboarding:
            RemoteAccessMetricsOnboardingView(state: controller.metricsOnboarding, platform: platform, copy: copy)
        case .menuBarRoster:
            RemoteAccessMenuBarRosterView(state: controller.menuBarRoster, platform: platform, copy: copy)
        }
    }

    private var sceneHeaderTitle: String {
        switch controller.scene {
        case .confirmationOwn, .confirmationGuest: copy.tr("远程访问确认", en: "Remote Access Confirmation")
        case .interactionUnavailable: copy.tr("无法当面确认", en: "Host Unavailable")
        case .shareRevocation: copy.tr("共享与撤销状态", en: "Share Revocation")
        case .deviceRemoval, .deviceRemovalChanged: copy.tr("移除设备确认", en: "Remove Device")
        case .metricsOnboarding: copy.tr("实时监控引导", en: "Live Metrics Setup")
        case .menuBarRoster: copy.tr("正在远程访问", en: "Active Remote Access")
        }
    }
}

#Preview("Mac · 60s Own Device Confirmation (Live Clock)") {
    RemoteAccessPrototypeRoot(scene: .confirmationOwn, platform: .macOS, clock: .live())
        .frame(width: 960, height: 760)
}

#Preview("Mac · Menu-Bar Roster + Orthogonal NetdNotice (Live)") {
    RemoteAccessPrototypeRoot(scene: .menuBarRoster, platform: .macOS, clock: .live())
        .frame(width: 1080, height: 700)
}

#Preview("iPhone · Interaction Unavailable (EN · Live)") {
    RemoteAccessPrototypeRoot(scene: .interactionUnavailable, platform: .iPhone, locale: .en, clock: .live())
        .frame(width: 393, height: 852)
}
