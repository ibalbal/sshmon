## Design review: ACC Remote Access Prototypes (ACC-00-H)

### Context & Verification Scope
- **Platforms & framework**: macOS and iOS (iPhone), native SwiftUI prototypes (`App/macOS/RemoteAccess/Prototypes/*.swift`).
- **App category & audience**: Native developer/ops terminal workbench (AirTTY) managing local PTYs, direct SSH, and Mesh remote access across Mac and iPhone.
- **What IS verified in this prototype**:
  - All 11 SwiftUI prototype source files (`App/macOS/RemoteAccess/Prototypes/*.swift`), workflow specification (`docs/refactor/design/remote-access/FLOW.md`), and all 64 scale-independent PNG renders (`docs/refactor/design/remote-access/{macos,iphone}-*-{light,dark}-{default,large}.png`).
  - Exact HIG iOS Dynamic Type point sizes (`RemoteAccessTypographySpec`: Large `17 pt` Body / `11 pt` Caption2; AX2 `33 pt` Body / `30 pt` Subheadline / `27 pt` Footnote; macOS Large `13 pt` Body / `10 pt` Footnote) with proportional `iconColumnWidth` (`53 pt` at iOS AX2 `.subheadline`, verified both by measuring all 9 rendered SF Symbols in `RemoteAccessPrototypeCapability.allCases` [widest `eye` `47 pt`, leaving `>= 6 pt` clearance] and by reading live SwiftUI layout frames via `RemoteAccessLayoutFramesPreferenceKey` asserting `iconFrame.width >= 52.5 pt`, `titleFrame.minX - iconFrame.maxX >= 7.5 pt`, and `titleFrame.maxX <= 393 pt`).
  - Real `393 × 852` `NSScrollView` AX2 scroll verification: hosting `RemoteAccessPrototypeRoot(scene: .confirmationOwn, platform: .iPhone)` at `.accessibility2` inside a `393 × 852` `NSHostingView` confirms `NSScrollView` exists, `documentView.bounds.width <= 394`, `documentView.bounds.height > 1052`, the entire Cancel Request button starts completely below the `852 pt` fold (`preScrollCancel.minY >= 852`), and programmatic scrolling brings the entire `>= 44 pt` button completely inside the visible `0...852 pt` viewport (`visibleViewportRect.contains(postScrollCancel)` + distinct top/bottom bitmaps + visible coral D10 callout).
  - Live rendered control layout-frame heights measured via `RemoteAccessLayoutFramesPreferenceKey` (`>= 28 pt` on the macOS menu-bar active pill button; `>= 44 pt` on the iPhone Cancel Request button) alongside `.contentShape(Rectangle())` and `RemoteAccessPlatformStyle.minControlTarget` constant assertions (actual pointer/touch hit-testing is deferred to live runtime wiring).
  - Exact direct and layered sRGB WCAG 2.1 AA contrast ratios computed directly from `RemoteAccessPalette` RGBA definitions across `card`, `insetWell` (including all 7 semantic colors directly on `card` and `insetWell` as rendered in structured Audit Log / Local Policy drawers), `menuBar`, `terminalCanvas`, all 7 semantic `card + tint` / `insetWell + tint` overlays, `primaryInk` across all tinted callouts, and `secondaryInk` on the `needsYou` queue footer — all asserted `>= 4.5:1` by `testFullWCAGAAContrastHitTargetsAndAX2IconClearance`.
  - Monotonic live-clock expiry re-sampling, host single-terminal-authority event bridging for cancel vs expiry (including sampling-counting cross-deadline verification), keyed async responder execution (`KeyedAsyncTestGate` with bounded timeout, `.stillUnavailable` business failure, non-cancellation & independent `CancellationError` recovery, stale-token rejection, dynamic device selection, keyed out-of-order `tapDisconnectAll()` partial failure + retry), synchronous preflight removal 409 lifecycle, local mutually exclusive metrics onboarding, all 4 revocation `Scope × Receipt` combinations in both `zh-Hans` and `en` (plus rendered 4-item view), zero-CJK checks over all `RemoteAccessPrototypeCopy(locale: .en)` outputs, exact full-string assertions for all 5 frozen §4.4 privacy disclosures (both ZH and EN), and non-confounded D10/menu-bar pixel assertions verified by `RemoteAccessPrototypeTests` (8/8 passing tests across `RemoteAccessPrototypeTests.swift` and `RemoteAccessPrototypeTests+VisualAudit.swift`).
- **What is deferred to production wiring (`ACC-01-H` / M4 / M5) and NOT claimed as verified here**:
  - Live iOS simulator / physical-device touch scrolling and pointer hit-testing, native AppKit hover/focus ring rendering, global macOS menu-bar command wiring (`Remote Access → Active Connections…`, `⇧⌘R`), and runtime VoiceOver countdown announcement cadence (open / 15s / timeout).
- **HIG references consulted (14 files)**: `accessibility.md`, `layout.md`, `typography.md`, `color.md`, `designing-for-macos.md`, `designing-for-ios.md`, `modality.md`, `alerts.md`, `popovers.md`, `privacy.md`, `onboarding.md`, `writing.md`, `buttons.md`, `the-menu-bar.md`.

### Summary
Overall rating: **Excellent** (**Critical: 0, High: 0**, Medium: 2, Low: 2).

The design's thesis is **"calm, honest security checkpoints that keep the terminal primary and never disguise irreversible power."** Its signature element is strict semantic separation across surfaces: AirTTY's reserved "Needs You" teal appears solely on the 60s confirmation surface, active remote access sits in an interactive solid-emerald menu-bar roster strictly orthogonal to the amber `NetdNoticeCallout` daemon-health strip (and disappears completely at zero active connections), and destructive device removal locks behind an immutable `planVersion` snapshot, phase-driven tense, and explicit offline acknowledgment.

### Critical
*None (0 findings).*

Issues caught and resolved during self-audit and R1–R5 reviews:
1. Initial dark-mode Surface 6 menu-bar pill paired white text on `#6EE0A8` (`1.63:1`, Critical). Replaced with solid emerald `RemoteAccessPalette.safeMintFill` (`#0A6B47`) + `#FFFFFF` ink (`6.54:1` in both light and dark modes), with `minHeight: platform.minControlTarget` (`28 pt`) verified via live rendered frame measurement.
2. Initial iPhone `.accessibility2` used custom `1.34×` sizing and inflated height. Replaced with Apple's exact HIG AX2 specification (`33 pt` Body / `30 pt` Subheadline / `27 pt` Footnote) inside a fixed `393 × 852` pt iPhone viewport with real `NSScrollView` scroll verification and `12 pt` rounded-rectangle AX badges.
3. Hardcoded `.frame(width: 18)` (and interim `41 pt` width against `47 pt` `eye` / `43 pt` `terminal` SF Symbols at iOS AX2 `30 pt`) risked icon-text overlap, and R2 iPhone confirmation omitted D10 `.fullOSShell`. Resolved structurally via `RemoteAccessTypographySpec.iconColumnWidth` (`ceil(pt * 1.75)` → `53 pt` at iOS AX2, verified both against measured SF Symbol widths and live rendered icon/title `CGRect` separation) and shared `RemoteAccessConfirmationDisclosuresStack` derived from `request.requiredPrivacyDisclosures`, visually re-verified on regenerated high-resolution PNGs.

### Improvements

- **[Medium · Platform Conventions · Menu Bar Reachability]**
  - **What**: Surface 6 showcases the macOS Menu Bar Extra and anchored roster popover (`RemoteAccessMenuBarRosterView.swift:42-90`), which macOS may hide on notched displays when many menu bar extras compete for space.
  - **Why**: `the-menu-bar.md › Menu bar extras`: *"Avoid relying on the presence of menu bar extras. The system hides and shows menu bar extras regularly... Consider exposing app-specific functionality in other ways, too."*
  - **Fix**: Keep the documented in-app fallback (`Remote Access → Active Connections…`, `⇧⌘R`, and Workbench toolbar entry in `FLOW.md §1 & §3`) mandatory during M4 production wiring so the active roster never depends solely on the menu bar extra.

- **[Medium · Accessibility · Time-Boxed Confirmation Modal]**
  - **What**: Surface 1 uses a 60-second countdown (`RemoteAccessConfirmationModalView.swift:52-92`), required by the `ACC-00-interface.md §2.7` security contract (auto-denies on timeout).
  - **Why**: `accessibility.md › Cognitive`: *"Minimize use of time-boxed interface elements. Views and controls that auto-dismiss on a timer can be problematic for people who need longer to process information, and for people who use assistive technologies that require more time to traverse the interface."*
  - **Fix**: Trade-off explicitly bounded in `FLOW.md §3`: timeout strictly fails closed (never auto-grants), countdown uses calm monospaced digits + determinate bar with zero flashing, VoiceOver live cadence (open / 15s / expiration) is specified for `ACC-01-H` wiring, and users can re-request or configure Always Allow locally on Mac for own approved devices.

- **[Low · Platform Conventions · Native System Controls on Wiring]**
  - **What**: Prototype views use `.buttonStyle(.plain)` rounded-rectangle buttons and an accessible SF Symbol checkbox (`RemoteAccessDeviceRemovalView.swift:284-318`) so macOS `NSHostingView` snapshots can render both macOS (`28 pt`) and iPhone (`44 pt`) control geometries deterministically inside one macOS XCTest target.
  - **Why**: `buttons.md › Style`: *"System buttons offer a range of styles that support customization while providing built-in interaction states, accessibility support, and appearance adaptation."*
  - **Fix**: Adopt native `.bordered` / `.borderedProminent` / macOS `Toggle(..., style: .checkbox)` hover and focus rings during `ACC-01-H` / M4 / M5 wiring while keeping the verified contrast, button-role discipline, and `minHeight` hit targets.

- **[Low · Visual Polish · Fingerprint Copy Affordance]**
  - **What**: Surface 4 displays the complete untruncated 64-hex `publicKeyFingerprint` in monospaced text (`RemoteAccessDeviceRemovalView.swift:186-194`) without an explicit inline copy button in the prototype.
  - **Why**: `designing-for-macos.md › Best practices`: *"Help people take advantage of high-precision input modes to perform pixel-perfect selections and edits."*
  - **Fix**: Enable `.textSelection(.enabled)` and a context-menu "Copy Fingerprint" command during M4/M5 wiring.

### Five-Dimension Audit Summary

#### Lens 1: Accessibility — 0 Critical
- **Dynamic Type, measured SF Symbol clearance & real `NSScrollView` adaptation**: Visually audited on regenerated `light-large` and `dark-large` (`accessibility2`) PNGs with true Apple HIG AX2 sizes (`33 pt` Body / `30 pt` Subheadline / `27 pt` Footnote on iPhone inside fixed `393 × 852` pt viewport with `ScrollView`; `1.55×` on macOS). `iconColumnWidth` scales to `53 pt` at iOS AX2, passing automated `>= measuredSymbolWidth + 4 pt` clearance across all 9 capability symbols, live rendered `titleFrame.minX - iconFrame.maxX >= 7.5 pt` separation within `393 pt`, and real `NSScrollView` scrolling bringing the Cancel button from below `852 pt` into the visible `0...852 pt` viewport (`typography.md › Supporting Dynamic Type`).
- **Type sizes**: Explicitly asserted in `testFullWCAGAAContrastHitTargetsAndAX2IconClearance`: iOS Large `17 pt` Body / `11 pt` Caption2, iOS AX2 `33 pt` Body / `30 pt` Subheadline / `27 pt` Footnote, and macOS Large `13 pt` Body / `10 pt` Footnote (`accessibility.md › Vision`, `typography.md › Specifications`).
- **Computed WCAG 2.1 AA Contrast across all asserted direct & layered surfaces (exact sRGB, all ≥ 4.5:1; global range `4.82:1 – 17.66:1`, automated in `testFullWCAGAAContrastHitTargetsAndAX2IconClearance`)**:

| Token Pair | Light (`card` / `well` / `card+10%` / `well+10%`) | Dark (`card` / `well` / `card+14%` / `well+14%`) |
| --- | :---: | :---: |
| Primary ink (`card` / `well` / `menuBar` / `terminal`) | 17.66 / 15.47 / 14.92 / 16.88 | 14.71 / 13.13 / 15.18 / 17.01 |
| Secondary ink (`card` / `well` / `menuBar` / `terminal`) | 7.57 / 6.63 / 6.39 / 7.23 | 7.46 / 6.66 / 7.70 / 8.62 |
| Secondary ink on own tint (`card+tint` / `well+tint`) | 6.51 / 5.74 | 5.70 / 5.07 |
| Tertiary ink (`card` / `well` / `terminal`) | 6.37 / 5.58 / 6.09 | 6.17 / 5.50 / 7.13 |
| Needs You (`#005A55` / `#6AE3D8`) | 8.10 / 7.10 / 6.89 / 6.07 | 10.58 / 9.45 / 7.59 / 6.74 |
| Action Text (`#134E9E` / `#73B3FF`) | 8.04 / 7.05 / 6.84 / 6.03 | 7.49 / 6.69 / 5.74 / 5.10 |
| Safe Mint (`#0A6B47` / `#6EE0A8`) (`terminal`: 6.25 / 11.59) | 6.54 / 5.73 / 5.63 / **4.97** | 10.03 / 8.95 / 7.28 / 6.46 |
| Warning Amber (`#944A0C` / `#F2B066`) | 6.48 / 5.68 / 5.59 / **4.93** | 8.70 / 7.77 / 6.52 / 5.79 |
| Destructive Coral (`#B91C1C` / `#FF8580`) | 6.48 / 5.68 / 5.47 / **4.82** | 6.95 / 6.20 / 5.47 / **4.88** |
| Privacy Indigo (`#3B38A8` / `#A3A8FF`) | 9.06 / 7.94 / 7.67 / 6.75 | 7.48 / 6.68 / 5.72 / 5.08 |
| Primary ink on any tinted callout (minimum across 7 tints × 2 bg) | **13.13:1** | **9.37:1** |
| Secondary ink on `needsYou` queue footer strip (`card+tint`) | **6.44:1** | **5.35:1** |
| Solid CTA Fills (`#FFFFFF` on Action / SafeMint / Destructive) | 7.34 / 6.54 / 6.48 | 7.34 / 6.54 / 5.46 |

- **Control targets & spacing**: Verified via `RemoteAccessPlatformStyle.minControlTarget` constants (`28 pt` / `44 pt`), `.contentShape(Rectangle())` on interactive containers, and live rendered layout-frame heights (`menuBarActivePill.height >= 28 pt`, `clientCancelButton.height >= 44 pt`), button spacing `8–10 pt`, checkbox spans full row (`accessibility.md › Mobility`; live pointer/touch hit-testing deferred to runtime wiring).
- **Beyond color alone & VoiceOver**: Every status pill and callout pairs an SF Symbol with explicit text; decorative glyphs and static desktop backdrop carry `.accessibilityHidden(true)`; checkboxes declare `.isToggle` + localized value; Disconnect buttons and the interactive menu-bar pill expose principal/count/expanded `accessibilityLabel` and `accessibilityValue` (`color.md › Inclusive color`).
- **Reduce Motion / Transparency / Increase Contrast**: Solid opaque surfaces satisfy Reduce Transparency natively; zero decorative animations or blinking; `colorSchemeContrast == .increased` strengthens borders (`0.42` / `0.62`).

#### Lens 2: Platform Conventions — 0 High
- **macOS (`designing-for-macos.md`, `modality.md`, `alerts.md`, `the-menu-bar.md`)**: Single-modal confirmation queue (`modality.md › Best practices`), Cancel/Deny bound to `.cancelAction`, destructive Remove Device never bound to Return (`buttons.md › Role`), interactive menu-bar active pill (`height >= 28 pt`) toggles popover and disappears completely at 0 connections (verified by top-30px pixel invariant), and `NetdNoticeCallout` stays strictly dedicated to daemon health.
- **iOS (`designing-for-ios.md`, `popovers.md`, `layout.md`)**: Compact iPhone uses full-width scrollable sheets inside `393 × 852` rather than popovers (`popovers.md › Mobile`), observes strictly its own single confirmation request (`RemoteAccessClientPendingRequestState`) with full D10/D17 capability-derived disclosures (verified via isolated `RemoteAccessConfirmationDisclosuresStack` & lower-band pixel assertions), keeps touch targets ≥ 44 pt, and exposes zero fake remote host-policy toggles (D2).
- **Light & dark parity**: Full 64-PNG matrix verified across light and dark appearances with zero app-specific appearance switch.

#### Lens 3: Visual Design & Craft — 0 High
- **Point of view**: Restrained developer-instrument visual system consistent with AirTTY's existing palette—no generic gradients, no decorative blurs over content layers (`color.md › Liquid Glass color`), one color per semantic meaning (`color.md › Best practices`).
- **Information-encoding structure**: Clearly distinguishes verified directory principal from self-reported device hints, separates local live P2P monitoring (inset card) from separate cloud snapshot upload (dashed border card, off by default), separates revocation scope from clock-driven host receipt state, and renders D10 shell warning consistently on both Mac and iPhone whenever `terminal.operate` is requested.
- **Restraint check**: Every card carries a concrete contract invariant (D1–D17 or §4.4); nothing decorative remains to trim.

#### Lens 4: Interaction — 0 High
- **Unified monotonic clock & responder runtime**: Live `#Preview` scenes sample real elapsed time via `ContinuousClock`: Surface 1 makes the host the single terminal authority over cancel vs expiry via `RemoteAccessConfirmationBus` while keeping the iPhone client isolated to its own `requestID`; Surface 2 runs async `performRetry` with `requestToken` cancellation, non-cancellation error recovery, and dynamic `selectedDevice` / `ConnectionPath`; Surface 3 ticks immutable `leaseExpiresAt` without masquerading elapsed leases as device confirmation; Surface 4 submits synchronously through `responder.serverPlanVersionForSubmission` to trigger `409 impactChanged`, refreshes clearing prior acknowledgment, and adapts header/body tense across `.preflight` / `.removed` / `.canceled(afterImpactChange:)`; Surface 5 manages local mutually exclusive onboarding (`enableQuietCompanionMonitoring` vs `keepOffForNow`); Surface 6 toggles popover from the `28 pt` menu-bar pill, executes async non-optimistic `tapDisconnect`/`tapDisconnectAll` with failure retention & error recovery, and opens real structured Audit Log and Local Policy drawers (`interaction-motion.md §3`, `onboarding.md › Best practices`).

#### Lens 5: Content & Writing — 0 High
- **Action-oriented, bilingual copy (`writing.md › Best practices`, `privacy.md › Best practices`)**: Every output method/property on `RemoteAccessPrototypeCopy(locale: .en)` (including Surface 2 `connectedToHost*` and all 4 `revocationReceiptDetail` strings) is asserted free of CJK scalars, all 8 macOS + 8 iPhone scenes render distinctly in EN vs ZH, English D15 includes both `"Allow Once"` and `"offline alerts"`, `retainedLocalWorkNote` actively formats from the removal snapshot, and all 5 frozen §4.4 privacy disclosures are asserted by exact full string in both ZH and EN.

### What Works (Keep in Production Wiring)
- **Strict visual orthogonality** between `NetdNoticeCallout` (amber daemon health in Workbench strip) and active remote access (interactive solid emerald menu-bar indicator + popover, hidden when empty).
- **Identity anti-spoofing hierarchy** in Surface 1: prominent verified directory principal + muted, explicitly labeled `设备自报名称（仅供参考）` / `Device-reported name (hint only)`.
- **Unified capability-derived disclosure stack** ensuring D10 (`terminal.operate`) and D17 (`Relay-Only`) never drift between macOS and iPhone confirmation surfaces.
- **Orthogonal scope vs receipt badges** in Surface 3 (`Recipient Revoked · Owner Can Reinstate` vs `Share Revoked · Irreversible`, paired independently with `Awaiting Device Confirmation` vs `Device Confirmed Disconnected`).
- **Dashed-border visual isolation** of the D15 "Upload Metrics Snapshots to Server (Separate · Off by Default)" card in Surface 5.
- **Immutable `planVersion` + full SHA-256 fingerprint + `impactChanged` inline refresh loop** in Surface 4 mirroring `NetdRestartConfirmationTarget`.
