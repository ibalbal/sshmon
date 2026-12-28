import AppKit
import Foundation
import Observation
import SSHMonCore
import SSHMonShared
import SwiftTerm

/// The one owner of `SSHShellView` host behavior shared by SSH and This Mac sessions.
///
/// The shell keeps the callbacks. This object keeps the state those callbacks change:
/// paste confirmation, copy and status chrome, selection, links, preferences, font zoom,
/// sticky command banner, focus, and viewport. A session adds only the callbacks that
/// are truly its own (SFTP, remote files, port forwards, the SSH route).
@MainActor
@Observable
final class MacTerminalHostBinding {
    let overlay = MacTerminalOverlayState()
    let appearanceStore: TerminalAppearanceStore
    /// Demo sessions share in-memory flags with their split companions and do not write defaults.
    let persistsPreferences: Bool
    let isDemo: Bool
    /// The defaults this host reads and writes. Nil when preferences are not persisted.
    @ObservationIgnored let preferenceDefaults: AirTTYPreferences?

    var inputFocused = false
    /// Single `@Observable` owner of local shell viewport cell capacity shared by `SSHTerminalSession`
    /// and `LocalPTYSession` so `ViewportFit.resolve(...)` reacts immediately to window/pane/font resizes.
    private(set) var localViewportSize = TerminalSize(cols: 80, rows: 24)
    var isInteractiveResizeActive = false
    var lastLocalLayoutChangeAt: ContinuousClock.Instant?
    var fitEvaluationTick: UInt64 = 0
    private(set) var inputActivityTick: UInt64 = 0
    private(set) var optionAsMeta: Bool
    private(set) var confirmMultilinePaste: Bool
    private(set) var copyOnSelect: Bool
    private(set) var allowMouseReporting: Bool
    private(set) var allowRightClickMouseReporting: Bool
    private(set) var temporaryFontSizeDelta: CGFloat = 0

    @ObservationIgnored weak var shell: SSHShellView?
    /// The core whose paste and OSC 52 requests this host is showing. Released only in `releaseBoundDriver`.
    @ObservationIgnored private(set) weak var boundCore: TerminalSessionCore?
    @ObservationIgnored private(set) var offersSFTP = false
    /// Split siblings, including this host. The tab sets this when it binds the pane.
    @ObservationIgnored var peerHosts: () -> [MacTerminalHostBinding] = { [] }
    @ObservationIgnored var directory: () -> String? = { nil }
    @ObservationIgnored var core: () -> TerminalSessionCore? = { nil }
    /// SSH handles every hit itself. This Mac leaves this nil and uses the local opener below.
    @ObservationIgnored var linkOverride: ((SemanticLinkHit, String, [String: String]) -> Bool)?
    @ObservationIgnored var onClear: (() -> Void)?
    @ObservationIgnored var onReapplyAppearance: (() -> Void)?
    @ObservationIgnored var onToggleFontLigatures: (() -> Void)?
    @ObservationIgnored var onToggleVisualBell: (() -> Void)?
    @ObservationIgnored var onToggleOSC52: (() -> Void)?
    @ObservationIgnored var onSelectOSC52: ((TerminalOSC52Policy) -> Void)?
    @ObservationIgnored var onRequestControl: (() -> Void)?
    @ObservationIgnored var onNewTab: (() -> Void)?
    @ObservationIgnored var onSwitchTab: ((Int) -> Void)?
    @ObservationIgnored var onSelectTab: ((Int) -> Void)?
    @ObservationIgnored var onAppearanceChanged: (() -> Void)?
    @ObservationIgnored var onLocalViewportSizeChanged: ((TerminalSize) -> Void)?

    @ObservationIgnored var onNewTabInDirectory: (() -> Void)? {
        didSet { shell?.newTabInCurrentDirectoryRequested = onNewTabInDirectory }
    }
    @ObservationIgnored var onOpenCommandPalette: (() -> Void)? {
        didSet { shell?.openCommandPaletteRequested = onOpenCommandPalette }
    }
    @ObservationIgnored var onOpenSFTP: (() -> Void)? {
        didSet {
            guard offersSFTP else { return }
            shell?.openSFTPRequested = onOpenSFTP
        }
    }

    /// The in-flight confirmed paste. Tests await this instead of sleeping.
    @ObservationIgnored var pasteDelivery: Task<TerminalDeliveryResult, Never>?
    @ObservationIgnored var copiedBannerTask: Task<Void, Never>?
    @ObservationIgnored var copiedBannerToken = UUID()
    @ObservationIgnored var statusToastTask: Task<Void, Never>?
    @ObservationIgnored var statusToastToken = UUID()
    @ObservationIgnored var preferencesObservation: NotificationObserverToken?
    @ObservationIgnored var viewportClock: any ViewportFitClock
    @ObservationIgnored var viewportSettleWindow: Duration
    @ObservationIgnored var viewportSettleTimer: (any ViewportFitTimerToken)?
    @ObservationIgnored var viewportSettleDeadline: ContinuousClock.Instant?
    @ObservationIgnored var viewportSettleGeneration: UInt64 = 0

    init(
        appearanceStore: TerminalAppearanceStore,
        persistsPreferences: Bool,
        isDemo: Bool = false,
        preferences: AirTTYPreferences? = nil,
        viewportClock: any ViewportFitClock = SystemViewportFitClock(),
        viewportSettleWindow: Duration = ViewportFit.defaultSettleWindow
    ) {
        self.appearanceStore = appearanceStore
        self.persistsPreferences = persistsPreferences
        self.isDemo = isDemo
        self.viewportClock = viewportClock
        self.viewportSettleWindow = viewportSettleWindow
        let saved = persistsPreferences ? (preferences ?? appearanceStore.defaults) : nil
        self.preferenceDefaults = saved
        optionAsMeta = SSHTerminalAppearance.preferredOptionAsMeta(defaults: saved)
        confirmMultilinePaste = SSHTerminalAppearance.preferredConfirmMultilinePaste(defaults: saved)
        copyOnSelect = SSHTerminalAppearance.preferredCopyOnSelect(defaults: saved)
        allowMouseReporting = SSHTerminalAppearance.preferredAllowMouseReporting(defaults: saved)
        allowRightClickMouseReporting = SSHTerminalAppearance.preferredRightClickMouseReporting(defaults: saved)
        preferencesObservation = NotificationObserverToken(
            name: SSHTerminalSession.preferencesDidChangeNotification
        ) { [weak self] notification in
            let senderID = (notification.object as AnyObject?).map(ObjectIdentifier.init)
            let selfID = self.map(ObjectIdentifier.init)
            Task { @MainActor [weak self] in
                guard let self, self.persistsPreferences else { return }
                if let senderID, senderID == selfID { return }
                self.applySavedPreferences()
            }
        }
    }

    /// Assigns the shared callbacks once. SSH-only callbacks stay on the session.
    func attach(shell: SSHShellView, offersSFTP: Bool) {
        self.shell = shell
        self.offersSFTP = offersSFTP
        shell.optionAsMetaKey = optionAsMeta
        shell.confirmMultilinePasteEnabled = confirmMultilinePaste
        shell.copyOnSelectEnabled = copyOnSelect
        shell.allowMouseReporting = allowMouseReporting
        shell.allowRightClickMouseReporting = allowRightClickMouseReporting

        shell.viewportChanged = { [weak self] in self?.refreshStickyCommandBanner() }
        shell.inputActivityChanged = { [weak self] seq in self?.inputActivityTick = seq }
        localViewportSize = TerminalSize(
            cols: max(2, shell.currentLayout.columns),
            rows: max(1, shell.currentLayout.rows)
        )
        isInteractiveResizeActive = shell.isInInteractiveLiveResize
        shell.localViewportSizeChanged = { [weak self] nextSize in
            self?.updateLocalViewportSize(nextSize)
        }
        shell.interactiveResizeStateChanged = { [weak self] active in
            self?.setInteractiveResizeActive(active)
        }
        syncViewportFitState()
        shell.selectionDidChange = { [weak self] selected in
            guard let self, self.overlay.canCopy != selected else { return }
            self.overlay.canCopy = selected
        }
        shell.windowKeyFocusChanged = { [weak self] focused in
            guard let self, self.inputFocused != focused else { return }
            self.inputFocused = focused
        }
        shell.fontAdjustment = { [weak self] amount in self?.changeFont(by: amount) }
        shell.resetFontRequested = { [weak self] in self?.resetFont() }
        shell.clearRequested = { [weak self] in self?.onClear?() }
        shell.appearanceChanged = { [weak self] in self?.onAppearanceChanged?() }
        shell.toggleOptionAsMetaRequested = { [weak self] in self?.toggleOptionAsMeta() }
        shell.toggleCopyOnSelectRequested = { [weak self] in self?.toggleCopyOnSelect() }
        shell.toggleAllowMouseReportingRequested = { [weak self] in self?.toggleAllowMouseReporting() }
        shell.toggleRightClickMouseReportingRequested = { [weak self] in self?.toggleAllowRightClickMouseReporting() }
        shell.toggleFontLigaturesRequested = { [weak self] in self?.onToggleFontLigatures?() }
        shell.toggleVisualBellRequested = { [weak self] in self?.onToggleVisualBell?() }
        shell.toggleAllowOSC52Requested = { [weak self] in self?.onToggleOSC52?() }
        shell.selectOSC52PolicyRequested = { [weak self] policy in self?.onSelectOSC52?(policy) }
        shell.osc52ConfirmRequested = { [weak self] text, byteCount in
            self?.stageOSC52ClipboardRequest(text: text, byteCount: byteCount)
        }
        shell.resetTerminalStateRequested = { [weak self] in self?.resetTerminalState() }
        shell.clipboardCopiedFeedback = { [weak self] in self?.flashCopiedBanner() }
        shell.semanticCommandStateChangedHandler = { [weak self] in self?.refreshStickyCommandBanner() }
        shell.currentDirectoryProvider = { [weak self] in self?.directory() }
        shell.semanticLinkOpened = { [weak self] hit, rawLink, params in
            self?.openSemanticLink(hit, rawLink: rawLink, params: params) ?? false
        }
        shell.multilinePasteRequested = { [weak self] pending in self?.stageMultilinePaste(pending) }
        shell.pasteDeliveryFeedback = { [weak self] _, message in
            self?.showStatusToast(message, durationMilliseconds: 3_000)
        }
        shell.requestControlRequested = { [weak self] in self?.onRequestControl?() }
        shell.newTabRequested = { [weak self] in self?.onNewTab?() }
        shell.switchTabByDeltaRequested = { [weak self] delta in self?.onSwitchTab?(delta) }
        shell.selectTabIndexRequested = { [weak self] index in self?.onSelectTab?(index) }
        shell.newTabInCurrentDirectoryRequested = onNewTabInDirectory
        shell.openCommandPaletteRequested = onOpenCommandPalette
        shell.openSFTPRequested = offersSFTP ? onOpenSFTP : nil
    }

    /// Binds `driver` to the shell. A different core ends the previous core's paste and OSC 52 first.
    func bind(driver: TerminalSessionCore, surfaceHost: (any MacTerminalSurfaceHosting)? = nil) {
        if boundCore !== driver {
            releaseBoundDriver()
        }
        boundCore = driver
        shell?.bind(driver: driver, surfaceHost: surfaceHost)
        syncViewportFitState()
    }

    /// Ends the relationship with the current shell and core, including pending paste and OSC 52.
    func detach() {
        releaseBoundDriver()
        shell?.unbind()
    }

    /// Copies another host's input preferences and applies them to this shell.
    func adoptPreferences(from other: MacTerminalHostBinding) {
        applyOptionAsMeta(other.optionAsMeta, persist: false, propagate: false)
        applyConfirmMultilinePaste(other.confirmMultilinePaste, persist: false, propagate: false)
        applyCopyOnSelect(other.copyOnSelect, persist: false, propagate: false)
        applyAllowMouseReporting(other.allowMouseReporting, persist: false, propagate: false)
        applyAllowRightClickMouseReporting(other.allowRightClickMouseReporting, persist: false, propagate: false)
    }

    private func updateLocalViewportSize(_ next: TerminalSize) {
        let clamped = TerminalSize(cols: max(2, next.cols), rows: max(1, next.rows))
        guard localViewportSize != clamped else { return }
        localViewportSize = clamped
        lastLocalLayoutChangeAt = viewportClock.now
        syncViewportFitState()
        onLocalViewportSizeChanged?(clamped)
    }

    /// The one place this host forgets the core it was bound to.
    private func releaseBoundDriver() {
        cancelTransientChrome()
        boundCore = nil
    }

    func openSemanticLink(_ hit: SemanticLinkHit, rawLink: String, params: [String: String]) -> Bool {
        if linkOverride?(hit, rawLink, params) == true { return true }
        switch hit {
        case .web(let url), .localhost(let url, _):
            shell?.browserOpener(url)
            return true
        case .file(let path, _, _):
            let expanded = (path as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                shell?.browserOpener(URL(fileURLWithPath: expanded))
            } else {
                showStatusToast("本机没有这个文件")
            }
            return true
        }
    }

    func changeFont(by amount: CGFloat) {
        let baseSize = CGFloat(appearanceStore.fontSize)
        let current = SSHTerminalAppearance.effectiveFontSize(
            baseSize: appearanceStore.fontSize,
            delta: temporaryFontSizeDelta
        )
        let next = SSHTerminalAppearance.effectiveFontSize(baseSize: Double(current), delta: amount)
        let nextDelta = next - baseSize
        guard abs(nextDelta - temporaryFontSizeDelta) > 0.001 else { return }
        temporaryFontSizeDelta = nextDelta
        onReapplyAppearance?()
    }

    func resetFont() {
        guard abs(temporaryFontSizeDelta) > 0.001 else { return }
        temporaryFontSizeDelta = 0
        onReapplyAppearance?()
    }

    func resetTerminalState() {
        guard let shell else { return }
        shell.resetTerminalModesPreservingHistory()
        shell.window?.makeFirstResponder(shell)
    }

    func refreshStickyCommandBanner() {
        guard let shell else { return }
        let next = shell.resolveStickyCommandBanner()
        if overlay.stickyCommandBanner != next {
            overlay.stickyCommandBanner = next
        }
    }

    func jumpToStickyBannerPrompt() {
        guard let banner = overlay.stickyCommandBanner, let shell else { return }
        shell.jumpToBufferRow(banner.promptBufferRow)
        refreshStickyCommandBanner()
    }

    func copyStickyBannerCommandOutput() {
        guard let banner = overlay.stickyCommandBanner else { return }
        Task { @MainActor [weak self] in
            guard let self, let shell = self.shell, let activeCore = self.core() else { return }
            let snapshot = await activeCore.semanticSnapshot()
            guard let block = snapshot.blocks.first(where: { $0.id == banner.blockID }) else { return }
            _ = await shell.copyCommandBlockOutput(block, revision: snapshot.revision, includeCommand: false)
        }
    }

    /// Drops paste, copy, toast, OSC 52, and the sticky banner of the shell bound to this host.
    ///
    /// `bind` and `detach` reach this through `releaseBoundDriver`, the one place the host
    /// forgets its core. Session teardown that leaves the shell bound (stop, forget) also
    /// calls it: the core is no longer a live write target, and a pending OSC 52 request
    /// would still write the clipboard. SSH reconnect and port forwards live on
    /// `SSHTerminalSession.linkChrome`.
    func cancelTransientChrome() {
        cancelViewportFitSettleTimer()
        copiedBannerTask?.cancel()
        copiedBannerTask = nil
        statusToastTask?.cancel()
        statusToastTask = nil
        pasteDelivery?.cancel()
        pasteDelivery = nil
        overlay.copiedBannerVisible = false
        overlay.statusToastMessage = nil
        overlay.pendingOSC52Clipboard = nil
        overlay.pendingMultilinePaste = nil
        overlay.stickyCommandBanner = nil
    }
}

extension MacTerminalHostBinding {
    func toggleOptionAsMeta() {
        applyOptionAsMeta(!optionAsMeta, persist: true, propagate: true)
    }

    func applyOptionAsMeta(_ value: Bool, persist: Bool, propagate: Bool) {
        let changed = optionAsMeta != value
        if changed { optionAsMeta = value }
        if shell?.optionAsMetaKey != value { shell?.optionAsMetaKey = value }
        propagateAndSave(changed: changed, persist: persist, propagate: propagate, save: {
            SSHTerminalAppearance.savePreferredOptionAsMeta(value, defaults: preferenceDefaults)
        }, applyPeer: { $0.applyOptionAsMeta(value, persist: false, propagate: false) })
    }

    func toggleConfirmMultilinePaste() {
        applyConfirmMultilinePaste(!confirmMultilinePaste, persist: true, propagate: true)
    }

    /// Updates the preference and the shell flag. A confirmation that is already showing stays
    /// until that pane confirms or cancels it.
    func applyConfirmMultilinePaste(_ value: Bool, persist: Bool, propagate: Bool) {
        let changed = confirmMultilinePaste != value
        if changed { confirmMultilinePaste = value }
        if shell?.confirmMultilinePasteEnabled != value { shell?.confirmMultilinePasteEnabled = value }
        propagateAndSave(changed: changed, persist: persist, propagate: propagate, save: {
            SSHTerminalAppearance.savePreferredConfirmMultilinePaste(value, defaults: preferenceDefaults)
        }, applyPeer: { $0.applyConfirmMultilinePaste(value, persist: false, propagate: false) })
    }

    func toggleCopyOnSelect() {
        applyCopyOnSelect(!copyOnSelect, persist: true, propagate: true)
    }

    func applyCopyOnSelect(_ value: Bool, persist: Bool, propagate: Bool) {
        let changed = copyOnSelect != value
        if changed { copyOnSelect = value }
        if shell?.copyOnSelectEnabled != value { shell?.copyOnSelectEnabled = value }
        propagateAndSave(changed: changed, persist: persist, propagate: propagate, save: {
            SSHTerminalAppearance.savePreferredCopyOnSelect(value, defaults: preferenceDefaults)
        }, applyPeer: { $0.applyCopyOnSelect(value, persist: false, propagate: false) })
    }

    func toggleAllowMouseReporting() {
        applyAllowMouseReporting(!allowMouseReporting, persist: true, propagate: true)
    }

    func applyAllowMouseReporting(_ value: Bool, persist: Bool, propagate: Bool) {
        let changed = allowMouseReporting != value
        if changed { allowMouseReporting = value }
        if shell?.allowMouseReporting != value { shell?.allowMouseReporting = value }
        propagateAndSave(changed: changed, persist: persist, propagate: propagate, save: {
            SSHTerminalAppearance.savePreferredAllowMouseReporting(value, defaults: preferenceDefaults)
        }, applyPeer: { $0.applyAllowMouseReporting(value, persist: false, propagate: false) })
    }

    func toggleAllowRightClickMouseReporting() {
        applyAllowRightClickMouseReporting(!allowRightClickMouseReporting, persist: true, propagate: true)
    }

    func applyAllowRightClickMouseReporting(_ value: Bool, persist: Bool, propagate: Bool) {
        let changed = allowRightClickMouseReporting != value
        if changed { allowRightClickMouseReporting = value }
        if shell?.allowRightClickMouseReporting != value { shell?.allowRightClickMouseReporting = value }
        propagateAndSave(changed: changed, persist: persist, propagate: propagate, save: {
            SSHTerminalAppearance.savePreferredRightClickMouseReporting(value, defaults: preferenceDefaults)
        }, applyPeer: { $0.applyAllowRightClickMouseReporting(value, persist: false, propagate: false) })
    }

    private func propagateAndSave(
        changed: Bool,
        persist: Bool,
        propagate: Bool,
        save: () -> Void,
        applyPeer: (MacTerminalHostBinding) -> Void
    ) {
        if propagate {
            for peer in peerHosts() where peer !== self {
                applyPeer(peer)
            }
        }
        guard changed, persist, persistsPreferences else { return }
        save()
        NotificationCenter.default.post(name: SSHTerminalSession.preferencesDidChangeNotification, object: self)
    }
}
