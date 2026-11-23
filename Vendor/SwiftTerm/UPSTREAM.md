# SwiftTerm

- Source: https://github.com/migueldeicaza/SwiftTerm
- Tag: `v1.13.0`
- Commit: `8e7a1e154f470e19c709a00a8768df348ba5fc43`
- License: MIT; see LICENSE.

The terminal engine, shared Apple renderer and macOS/iOS frontends are vendored.
Examples, upstream test suites and benchmark tooling are omitted.
Package.swift is a library-only manifest so builds do not need to download
upstream demo/benchmark dependencies. No SSH or credential handling lives here.
The optional shader is copied unchanged as `Resources/Shaders.metal.txt` and
loaded by the existing runtime compiler fallback. The original `.metal` source
is excluded from build inputs so Xcode does not require an optional Metal
toolchain for the default CoreGraphics terminal.

Two access-control-only changes expose existing methods as `open` instead of
`public`: `TerminalView.draw` (clear the transparent backing before redrawing)
and `LocalProcessTerminalView.clipboardCopy` (disable unsolicited remote OSC 52
clipboard writes). Their upstream implementations are unchanged.

The optional Metal resource lookup first checks the signed app's
`Contents/Resources` before the standard SwiftPM Bundle.module fallback, so
packaged applications do not depend on the development machine's build path.

SSHMon terminal polish (0.4.1):
- Expose overlay scroller configuration, row height, history distance, alternate
  buffer and selection state. Default font spacing and legacy scroller are unchanged.
- Expose scrollWheel and mouseExited as open so the app can accumulate precise
  trackpad deltas and fade the native overlay indicator without replacing it.
- Add an opt-in macOS line-height multiplier shared by painting and PTY geometry.
  Font changes now use the normal size-change path, retaining full-screen modes.
- Manual viewport changes set the engine's existing userScrolling flag. New output
  stays behind the inspected history until the user returns to the bottom.
- Preserve a manual selection during ordinary shell output; reset it only when
  an application has actually requested mouse reporting.

SSHMon terminal polish (0.6.0–0.6.2):
- Add opt-in `clearsDefaultBackground` on macOS `TerminalView` so un-inverted
  default cell backgrounds render transparent over window vibrance while
  `nativeBackgroundColor` remains an opaque semantic surface color for SGR 7
  inverse video, SGR 2 dim blending and OSC 8 link previews.
- Expose `TerminalView.keyDown` and `LocalProcessTerminalView`'s `requestOpenLink`
  and `bell` as `open` so subclasses can customize keyboard handling, link
  activation and terminal bell feedback.
- Localize `TerminalFindBarView` placeholder, option label and tooltips to Chinese.
- Preserve `NSFontDescriptor` `.cascadeList` across bold/italic/boldItalic font
  variants (`MacTerminalView.FontSet`) so Nerd Font and CJK fallback cascades
  survive SGR bold/italic transitions.
- Isolate multi-scalar graphemes (emoji ZWJ, variation selectors, SMP symbols)
  into single-cell `ViewLineSegment`s (`AppleTerminalView.buildAttributedString`)
  and render inline CJK/IME marked-text preedit overlays aligned to the cell grid.
- Add per-row CoreText shaped-run caching (`rowRenderCache` / `RowRenderCacheKey`),
  committed viewport snapshots (`captureCommittedViewport`), DEC 2026 synchronized
  output frame gating, and adaptive interactive/streaming display coalescing
  (`queuePendingDisplay`) to eliminate AI CLI flicker during destructive erases.
- Encode Shift-modified special keys consistently across Kitty keyboard protocol,
  xterm `modifyOtherKeys`, and standard VT sequences.

SSHMon terminal rendering fixes (0.6.3):
- Replace `ObjectIdentifier`-based `BufferLine.cacheIdentity` inheritance with a
  thread-safe, globally monotonic `UInt64` identity (`BufferLine.swift`,
  `AppleTerminalView.swift`, `MacTerminalView.swift`):
  - `BufferLine(from:)` and `BufferLine.clear(with:)` allocate a fresh `cacheIdentity`
    so newly scrolled or recycled lines copied from a shared blank template never
    collide in `rowRenderCache` or reuse freed heap addresses.
  - Add internal `BufferLine(snapshotOf:)` exclusively for `captureCommittedViewport()`
    read-only snapshots so unchanged committed lines retain identity matching.
- In `AppleTerminalView.updateDisplay(notifyAccessibility:)`, restrict partial
  dirty-rect optimization to `displayBuffer.yDisp == displayBuffer.yBase`; fall
  back to full-viewport invalidation (`bounds` / full visible Metal row range)
  whenever scrolled into history (`yDisp != yBase`) so active-screen `rowStart...rowEnd`
  indices never miss shifted viewport rows.
