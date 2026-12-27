import Foundation

/// Exhaustive classification of automatic terminal escape-sequence queries that
/// can cause the emulator to emit response bytes back to the connected process.
///
/// Every automatic query handler in `Terminal` and `KittyGraphics` routes through
/// `Terminal.sendQueryResponse(_:_:)` / `Terminal.allowsQueryResponse(_:)`.
/// User-initiated input (keyboard, mouse, paste, focus events) is never gated here.
public enum TerminalQueryKind: Sendable, Hashable, CaseIterable {
    /// `CSI 5 n` (DSR operating status), `CSI 6 n` (CPR), `CSI ? 6 n` (DECXCPR).
    case deviceStatus
    /// `CSI c` / `CSI 0 c` (DA1 primary device attributes).
    case primaryDeviceAttributes
    /// `CSI ? Pm $ p` / `CSI Pm $ p` (DECRQM mode status report).
    case modeStatus
    /// `CSI ? u` (Kitty keyboard enhancement flags query).
    case kittyKeyboard
    /// `CSI ? 4 m` (XTQMODKEYS `modifyOtherKeys` query).
    case modifyOtherKeys
    /// `CSI > c` / `CSI > 0 c` (DA2 secondary device attributes) and `CSI = c` (DA3).
    case secondaryDeviceAttributes
    /// `CSI > q` / `CSI > 0 q` (XTVERSION emulator identity/version query).
    case terminalVersion
    /// `OSC 4 ; idx ; ?`, `OSC 10 ; ?`, `OSC 11 ; ?`, `OSC 12 ; ?` (host theme/palette queries).
    case colorPalette
    /// `XTWINOPS` query reports (`CSI 11/13/14/15/16/18/19/20/21 t`).
    case windowMetrics
    /// `DCS $ q <Pt> ST` (DECRQSS request status string).
    case statusString
    /// `CSI ... * y` (DECRQCRA rectangular area checksum).
    case rectangularChecksum
    /// DEC private DSRs beyond `?6n` (`CSI ? 15/25/26/55/56/62/63/75/85 n`).
    case extendedDeviceStatus
    /// Kitty Graphics APC replies (`APC G ... ; OK/ERR ST`, including `a=q` capability probe).
    case kittyGraphics
}

/// Namespace for `DECRQM` (`CSI [?] Pm $ p`) mode-status queries.
public enum TerminalModeNamespace: Sendable, Hashable {
    /// Standard ANSI mode (`CSI Pm $ p`).
    case ansi
    /// DEC private mode (`CSI ? Pm $ p`).
    case decPrivate
}

/// Centralized policy controlling which automatic terminal escape-sequence queries
/// may emit response bytes back to the connected backend.
///
/// Defaults to `.remoteSafe` (fail-closed) so remote sessions never leak emulator
/// identity (`XTVERSION`), host theme palette (`OSC 4/10/11/12`), host window/pixel
/// geometry (`XTWINOPS`, `DECRQM ?3`, pixel-dependent image cursor displacement),
/// `DA2`/`DA3`, `DECRQSS`, `DECRQCRA`, legacy private DSRs, `XTQMODKEYS`,
/// non-essential `DECRQM` extensions/unknown-mode enumeration, or Kitty protocol
/// probes unless explicitly opted in.
public struct TerminalQueryResponsePolicy: Sendable, Equatable, Hashable {
    public enum Profile: Sendable, Equatable, Hashable {
        case remoteSafe
        case localFull
    }

    /// Essential interactive DEC private modes whose state is controlled solely by the session
    /// without coupling to excluded extension modes, host geometry (`?3`), pixel capabilities (`?1016`),
    /// or implementation extensions (`?2026`/`?2027`). Mouse-protocol modes (`1000/1002/1003/1006`)
    /// are excluded so shared `mouseProtocol` state cannot indirectly probe `1005`/`1015`/`1016`.
    public static let remoteSafeAllowedDECModes: Set<Int> = [
        1, 7, 25, 47, 1004, 2004
    ]

    /// Essential interactive ANSI modes allowed via `DECRQM` (`CSI Pm $ p`) under `.remoteSafe`.
    public static let remoteSafeAllowedANSIModes: Set<Int> = [4, 20]

    public let profile: Profile
    public let allowKittyKeyboardQuery: Bool

    private init(profile: Profile, allowKittyKeyboardQuery: Bool) {
        self.profile = profile
        self.allowKittyKeyboardQuery = allowKittyKeyboardQuery
    }

    /// Strict fail-closed policy for remote sessions (SSH / Mesh):
    /// allows essential interactive queries (`DSR`/`CPR`, minimal standard `DA1`, allowlisted `DECRQM`)
    /// and suppresses all fingerprinting, theme-color, window-geometry, and extension probes.
    public static let remoteSafe = Self(profile: .remoteSafe, allowKittyKeyboardQuery: false)

    /// Remote-safe policy with explicit opt-in control for Kitty keyboard mode queries (`CSI ? u`).
    public static func remoteSafe(allowKittyKeyboardQuery: Bool) -> Self {
        Self(profile: .remoteSafe, allowKittyKeyboardQuery: allowKittyKeyboardQuery)
    }

    /// Full compatibility policy for trusted local host PTY sessions.
    /// (OSC 52 clipboard read `?` remains unconditionally blocked regardless of policy.)
    public static let localFull = Self(profile: .localFull, allowKittyKeyboardQuery: true)

    /// Returns whether the emulator may emit an automatic response for `kind`.
    /// Note: under `.remoteSafe`, generic `.modeStatus` returns `false` so `DECRQM` replies
    /// cannot bypass per-mode allowlisting in `allowsModeStatusQuery(namespace:mode:)`.
    public func allows(_ kind: TerminalQueryKind) -> Bool {
        switch profile {
        case .localFull:
            return true
        case .remoteSafe:
            switch kind {
            case .deviceStatus, .primaryDeviceAttributes:
                return true
            case .kittyKeyboard:
                return allowKittyKeyboardQuery
            case .modeStatus,
                 .modifyOtherKeys,
                 .secondaryDeviceAttributes,
                 .terminalVersion,
                 .colorPalette,
                 .windowMetrics,
                 .statusString,
                 .rectangularChecksum,
                 .extendedDeviceStatus,
                 .kittyGraphics:
                return false
            }
        }
    }

    /// Returns whether `DECRQM` (`CSI [?] Pm $ p`) may emit a reply for `(namespace, mode)`.
    /// Under `.remoteSafe`, restricts replies to `remoteSafeAllowedDECModes` /
    /// `remoteSafeAllowedANSIModes`, suppressing geometry (`?3`), extension capability probes
    /// (`?1016`, `?2026`, `?2027`, etc.), missing-mode queries, and unknown-mode enumeration.
    public func allowsModeStatusQuery(namespace: TerminalModeNamespace, mode: Int?) -> Bool {
        switch profile {
        case .localFull:
            return true
        case .remoteSafe:
            guard let mode else { return false }
            switch namespace {
            case .decPrivate:
                return Self.remoteSafeAllowedDECModes.contains(mode)
            case .ansi:
                return Self.remoteSafeAllowedANSIModes.contains(mode)
            }
        }
    }

    /// Whether `DA1` (`CSI c`) emits a minimal, non-fingerprinting VT220+ANSI-color
    /// reply (`CSI ? 62 ; 22 c`) instead of the full emulator capability vector.
    public var usesMinimalPrimaryDA: Bool {
        profile == .remoteSafe
    }

    /// Whether remote-observable inline image grid sizing and cursor advancement must use
    /// canonical fixed virtual cell metrics (`TerminalCellMetrics.default`) instead of
    /// host rendering pixel metrics, preventing pixel-size leaks through `CSI 6 n` CPR.
    public var isolatesHostCellMetrics: Bool {
        profile == .remoteSafe
    }

    /// Resolves the cell metrics exposed to protocol-level image placement, relayout,
    /// and cursor advancement under this policy (single source of truth for current and target policies).
    public func protocolCellMetrics(hostMetrics: TerminalCellMetrics) -> TerminalCellMetrics {
        isolatesHostCellMetrics ? .default : hostMetrics
    }
}

extension Terminal {
    var queryResponsePolicy: TerminalQueryResponsePolicy {
        get { options.queryResponsePolicy }
        set { options.queryResponsePolicy = newValue }
    }

    func allowsQueryResponse(_ kind: TerminalQueryKind) -> Bool {
        options.queryResponsePolicy.allows(kind)
    }

    func allowsModeStatusQuery(namespace: TerminalModeNamespace, mode: Int?) -> Bool {
        options.queryResponsePolicy.allowsModeStatusQuery(namespace: namespace, mode: mode)
    }

    func sendQueryResponse(_ kind: TerminalQueryKind, _ items: Any...) {
        guard allowsQueryResponse(kind) else { return }
        sendResponseItems(items)
    }

    func sendModeStatusResponse(namespace: TerminalModeNamespace, mode: Int?, status: Int) {
        guard allowsModeStatusQuery(namespace: namespace, mode: mode) else { return }
        guard let mode else {
            sendResponseItems([cc.CSI, ";\(status)$y"])
            return
        }
        switch namespace {
        case .decPrivate:
            sendResponseItems([cc.CSI, "?\(mode);\(status)$y"])
        case .ansi:
            sendResponseItems([cc.CSI, "\(mode);\(status)$y"])
        }
    }

    /// Cell metrics exposed to protocol-level image placement & cursor advancement.
    func protocolCellMetrics(hostMetrics: TerminalCellMetrics) -> TerminalCellMetrics {
        options.queryResponsePolicy.protocolCellMetrics(hostMetrics: hostMetrics)
    }

    /// Cell pixel size exposed to protocol-level Kitty layout & offset clamping.
    func protocolCellSizeInPixels() -> (width: Int, height: Int)? {
        if options.queryResponsePolicy.isolatesHostCellMetrics {
            let canonical = TerminalCellMetrics.default
            return (canonical.cellWidthPx, canonical.cellHeightPx)
        }
        return tdel.cellSizeInPixels(source: self)
    }
}

extension TerminalStateGuard {
    /// Active centralized query response policy owned by the underlying terminal options.
    public var queryResponsePolicy: TerminalQueryResponsePolicy {
        withViewportLock { $0.options.queryResponsePolicy }
    }
}
