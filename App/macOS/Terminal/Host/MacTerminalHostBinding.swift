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
    let overlay = SSHTerminalSession.ViewportOverlayState()
    let appearanceStore: TerminalAppearanceStore
    /// Demo sessions share in-memory flags with their split companions and do not write defaults.
    let persistsPreferences: Bool
    /// The defaults this host reads and writes. Nil when preferences are not persisted.
    @ObservationIgnored let preferenceDefaults: AirTTYPreferences?

    var inputFocused = false
    var optionAsMeta: Bool
    var confirmMultilinePaste: Bool
    var copyOnSelect: Bool
    var allowMouseReporting: Bool
    var allowRightClickMouseReporting: Bool
    var temporaryFontSizeDelta: CGFloat = 0

    @ObservationIgnored weak var shell: SSHShellView?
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

    init(
        appearanceStore: TerminalAppearanceStore,
        persistsPreferences: Bool,
        preferences: AirTTYPreferences? = nil
    ) {
        self.appearanceStore = appearanceStore
        self.persistsPreferences = persistsPreferences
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

    /// Drops paste, copy, toast, OSC 52, and sticky chrome. SSH reconnect and port-forward
    /// state stays on the session overlay fields.
    func cancelTransientChrome() {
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
