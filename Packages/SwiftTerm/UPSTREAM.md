# SwiftTerm

- Source: https://github.com/migueldeicaza/SwiftTerm
- Tag: `v1.13.0`
- Commit: `8e7a1e154f470e19c709a00a8768df348ba5fc43`
- License: MIT; see LICENSE.

The terminal engine, shared Apple renderer and macOS/iOS frontends are vendored.
Examples, upstream test suites and benchmark tooling are omitted.
Package.swift is a library-only manifest so builds do not need to download
upstream demo/benchmark dependencies. No SSH or credential handling lives here.
Metal shaders (`Sources/SwiftTerm/Apple/Metal/Shaders.metal`) are compiled at
build time via SwiftPM `.process(...)` into `SwiftTerm_SwiftTerm.bundle`'s
`default.metallib` and loaded directly via `MTLDevice.makeDefaultLibrary(bundle: .module)`
on both macOS 15+ and iOS 17+. `Resources/Shaders.metal.txt`, runtime MSL
compilation, and candidate bundle path searches have been removed.

Two access-control-only changes expose existing methods as `open` instead of
`public`: `TerminalView.draw` (clear the transparent backing before redrawing)
and `LocalProcessTerminalView.clipboardCopy` (disable unsolicited remote OSC 52
clipboard writes). Their upstream implementations are unchanged.

(Legacy packaged-app `Contents/Resources` Metal lookup was removed in P2-04 in
favor of build-time compiled `Bundle.module` metallib loading.)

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

SSHMon terminal scrollback, rendering & latency fixes (0.6.4):
- Fix `Buffer.getLinesToRemove` (`Buffer.swift`) passing `lines` instead of
  `wrappedLines` when reflowing wider, preventing scrollback wrapped-line corruption.
- Optimize DEC 2026 synchronized output (`Terminal.swift`, `Buffer.swift`,
  `CircularList.swift`):
  - Share scrollback via copy-on-write (`CircularBufferLineList(shallowCopyOf:)`) and
    snapshot only active viewport rows (`yBase..<total`) with `BufferLine(snapshotOf:)`
    instead of deep-cloning `yDisp..<total` with fresh identities when scrolled up.
  - Skip snapshot allocation and preserve exact dirty row ranges when `?2026h...?2026l`
    completes cleanly within a single `parse(buffer:)` chunk without scrolling.
  - Convert `splice` dirty callbacks in `scroll` and `cmdScrollUp` from buffer indices
    to viewport-relative rows.
  - Expose `Terminal.getActiveLine(row:)` to read active-screen rows (`yBase + row`)
    independently of user scrollback (`yDisp`).
- Harden CoreGraphics rendering and scrolling (`AppleTerminalView.swift`,
  `MacTerminalView.swift`):
  - Clamp `drawTerminalContents` row iteration strictly to the visible viewport
    `[yDisp, yDisp + rows)` so scrolled-up frames never draw half-clipped out-of-viewport
    rows at the top/bottom edges, and reset `context.textMatrix = .identity` before
    drawing glyphs.
  - Derive exact per-run column ranges and per-glyph columns from `CTRunGetStringRange`
    and `CTRunGetStringIndices`, pre-resolve CGColors/decorations in `CachedRowRenderEntry`,
    reuse a single `[CGPoint]` scratch buffer, skip empty background passes, and replace
    whole-cache `removeAll()` wipes at 512 entries with LRU pruning at 1024 entries.
  - Cancel pending `displayWorkItem` on `scrollTo(row:)`, clear stale dirty ranges, skip
    `committedViewport` snapshots when scrolled purely into history, and guard
    `activeCommitted` to matching `yDisp` overlapping the active screen.
  - Widen interactive user-input echo window to 450 ms (with immediate flush for
    populated <=4-row inline prompt redraws and completed DEC 2026 frames) and perform
    incremental dirty-row updates in `captureCommittedViewport`.
- Add a direct non-blocking PTY write fast path in `LocalProcess.send` (`LocalProcess.swift`)
  when no write backlog is queued, eliminating per-keystroke GCD queue hops while
  preserving strict FIFO ordering under backpressure.

SSHMon terminal paste security hardening & split focus (0.6.5):
- Expose `TerminalView.becomeFirstResponder` as `open` (`MacTerminalView.swift`) so split-pane
  subclasses can track active responder focus transitions natively.
- Sanitize pasted strings in `TerminalView.insertText(_:replacementRange:isPaste:)`
  (`MacTerminalView.swift` via `TerminalView.sanitizePastedText`) whenever `isPaste` is
  `true`: strip bracketed-paste framing sequences (`\u{1b}[200~`, `\u{1b}[201~`,
  `\u{009b}200~`, `\u{009b}201~`) as well as any remaining `ESC` (`0x1B`), C1 `CSI`
  (`0x9B`) and `NUL` (`0x00`) scalars before framing or sending pasted bytes, preventing
  clipboard payloads from breaking out of bracketed paste mode or injecting CSI/OSC
  control sequences.

SSHMon terminal engine upgrades (0.7.0):
- Physically accurate linear-space Metal gamma blending, luminance stem correction &
  120Hz ProMotion VSync pacing (`Apple/Metal/MetalColorSpace.swift`,
  `Apple/Metal/Shaders.metal`, `Resources/Shaders.metal.txt`,
  `Apple/Metal/MetalPipelineLibrary.swift`, `Apple/Metal/CoreTextGlyphRasterizer.swift`,
  `Apple/Metal/MetalGeometryAndCaching.swift`, `Apple/Metal/MetalTerminalRenderer.swift`,
  `Apple/TerminalDisplayScheduler.swift`, `Mac/MacTerminalView.swift`):
  - Switch `MetalPipelineSet.preferredColorPixelFormat` and `MTKView`/`CAMetalLayer`
    targets to `.bgra8Unorm_srgb`, convert all CPU-built cell/overlay colors from IEC
    61966-2-1 sRGB to linear light (`MetalColorSpace.linearSIMD`), and decode color/RGBA
    atlas samples in MSL (`srgb_to_linear`) so GPU alpha blending operates in physically
    linear light.
  - Apply Ghostty/Kitty-style Rec.709 luminance-aware stem weight correction
    (`stem_corrected_linear_alpha`, polarity-interpolated gamma `1.75` light-on-dark to
    `1.45` dark-on-light) in `glyph_fragment` and `text_fragment` using the effective
    linear background luminance stored per cell/vertex (`styleParams.z`), preserving
    crisp stems on dark themes without haloing and preventing muddy/heavy ink on light
    themes (e.g. Catppuccin Latte).
  - Disable legacy synthetic font dilation in `CoreTextGlyphRasterizer`, add a 1px AA
    raster margin, and snap glyph placement origins to integer device pixels
    (`MetalGeometry.placementRectForGlyph`) while aspect-fitting oversized isolated
    PUA/Nerd Font/emoji glyphs cleanly inside `columnWidth * cellWidth`.
  - Drive Metal frames via `NSView.displayLink` (`CADisplayLink` with `CAFrameRateRange(minimum: 60,
    maximum: 120, preferred: 120)`, auto-paused at 0% idle CPU, preserving `MTKView.currentDrawable`
    and `presentsWithTransaction` live-resize compatibility) on macOS 14+ and align
    `TerminalDisplayScheduler` streaming coalescing to `NSView.displayLink` VSync ticks
    (`minIntervalNs = 7.5 ms`).
- Complete procedural pixel-perfect geometric glyph suite (`Apple/ProceduralGlyphCanvas.swift`,
  `Apple/ProceduralGlyphRenderer.swift`,
  `Apple/ProceduralGeometricAndSextantRenderer.swift`, `Apple/AppleTerminalView.swift`,
  `Apple/Metal/MetalAtlasAndTextureStore.swift`, `Apple/Metal/MetalRowBuilder+Graphics.swift`):
  - Procedurally render Powerline (`U+E0A0...U+E0D7`: hard/soft arrows, rounded caps,
    diagonal slants, flames, pixelated squares, waveforms, LEGO/ice/honeycomb dividers,
    branch/lock/line-number symbols), Braille (`U+2800...U+28FF`), Geometric Shapes
    (`U+25A0...U+25FF`), and Legacy Computing Sextants & Smooth Mosaics
    (`U+1FB00...U+1FBFF`) in both CoreGraphics and Metal.
  - Snap adjacent horizontal (`round(col * cellWidth * scale)`) and vertical
    (`gridEdgePx`) cell boundaries monotonically to exact integer device pixels so
    adjacent cells and fractional `lineHeightMultiplier` values (e.g. `1.12`) never
    produce 1px hairline seams.
- Opt-in programming font ligatures & `DECSET 2027` grapheme cluster mode
  (`Mac/MacTerminalView.swift`, `Apple/AppleTerminalView.swift`,
  `Apple/Metal/MetalGeometryAndCaching.swift`, `Apple/Metal/MetalRowBuilder.swift`,
  `Terminal.swift`, `Utilities.swift`):
  - Expose `TerminalView.fontLigaturesEnabled` (`false` by default), propagating
    `.ligature = 1` across CoreGraphics `CTLine` shaping and `MetalShaperCache` while
    un-ligating any contiguous ASCII operator cluster (`->`, `=>`, `!==`, `===`, `::`,
    `>=`, etc.) under the active cursor (`ligatureSuppressedColumnsForCursor`) and
    invalidating affected row caches as the cursor traverses ligatures.
  - Implement `DECSET 2027` (`CSI ? 2027 h/l` and `DECRQM 2027` -> `CSI ? 2027 ; 1/2 $ y`)
    via `Terminal.isGraphemeClusterModeEnabled` and `UnicodeUtil.graphemeClusterColumnWidth`
    for accurate ZWJ emoji, `VS16` (`U+FE0F`), keycap, and regional-indicator flag widths.
- First-class `OSC 133` semantic shell integration, `OSC 777` notifications, UTF-8
  `OSC 8` & `SemanticLinkHit` (`SemanticCommandBlock.swift`,
  `SemanticShellIntegration.swift`, `SemanticLinkHit.swift`, `BufferLine.swift`,
  `Buffer.swift`, `EscapeSequenceParser.swift`, `Terminal.swift`,
  `Apple/TerminalViewDelegate.swift`, `Mac/MacTerminalView.swift`,
  `Mac/MacLocalTerminalView.swift`):
  - Track `OSC 133 ; A/B/C/D` prompt, command, output, exit code, and timestamps via
    `SemanticCommandTracker` and `BufferLine.semanticMarkers`, remapping markers across
    circular scrollback eviction, `changeHistorySize`, and `reflowWider`/`reflowNarrower`.
  - Expose `SemanticCommandBlock`, `semanticCommandBlocks`,
    `previousCommandPromptRow(from:)`, `nextCommandPromptRow(from:)`,
    `scrollToPreviousCommandPrompt()`, `scrollToNextCommandPrompt()`,
    `extractCommandOutput(for:)`, and defaulted `semanticCommandStateChanged`.
  - Parse `OSC 777 ; notify ; <title> ; <body>` and forward via defaulted
    `TerminalDelegate.notify` / `TerminalViewDelegate.terminalNotification`.
  - Decode `OSC 8` hyperlink payloads as UTF-8 instead of ASCII (`maxSplits: 1` preserving
    `=` query parameters) and classify explicit/implicit links (including bare
    `localhost:<port>`) into `SemanticLinkHit` (`.web`, `.localhost`, `.file`).
- Multi-match viewport search highlighting & scrollbar tick marks (`SearchState.swift`,
  `SearchService.swift`, `TerminalViewSearch.swift`, `Mac/MacFindBarView.swift`,
  `Apple/AppleTerminalView.swift`, `Apple/Metal/MetalRowBuilder.swift`,
  `Mac/MacTerminalView.swift`):
  - Decouple canvas search highlighting from `SelectionService`, rendering all viewport
    matches simultaneously with an inactive amber tint and an active-match accent pill in
    both CoreGraphics and Metal while preserving independent user text selections.
  - Add a live `"3 / 42"` / `"0 / 0"` match readout in `TerminalFindBarView` and
    proportional right-edge match position tick marks via `TerminalSearchTickBarView`.

AirTTY P2-03 (parser ownership, frame copies and checkpoints)

- `Concurrency/TerminalStateGuard.swift` transfers exclusive ownership of an
  idle engine to a serial parser. Its unfair lock covers writes and viewport
  scalars. The parser gives pending viewport requests a turn between slices
  and can read stable content outside the lock. `TerminalParseBudget` caps
  each slice at 64 KiB or 2 ms, with a clock check every 256 bytes.
- `Terminal.swift` exposes the DEC 2026 deadline. Guarded engines use 150 ms
  and skip display snapshots. `Apple/TerminalViewDeadline.swift` and the
  macOS, shared Apple and mobile delegates retain the old one-second timeout
  on the main queue. Existing view feed, committed viewport and drawing paths
  remain in use.
- `Concurrency/TerminalEventCollector.swift` collects ordered delegate events,
  including byte-exact PTY replies, OSC 7/9/52/133/777, screen and mode changes.
  `TerminalDelegate.semanticMark(source:_:)` carries each OSC 133 marker and
  defaults to `semanticCommandStateChanged(source:)` for existing views.
- `EscapeSequenceParser.swift` preserves split UTF-8 in OSC/APC, honors C1 ST,
  completes DCS when its terminator arrives separately and discards cancelled
  handlers. `Terminal.handlePrint` keeps DEL and disabled autowrap off the
  bulk path. `Buffer.insertAsciiRun` updates a contiguous span in one edit.
- `BufferLine.contentGeneration` reserves disjoint monotonic ranges for
  content and metadata changes. `CircularBufferLineList.existingLine` reads
  without creating rows. `Concurrency/TerminalRenderSource.swift` reuses
  overlapping rows by generation, copies resolved graphemes and OSC 8 links,
  includes one available row on either side and gates copies during DEC 2026.
- `Concurrency/TerminalViewport.swift` adds bounded scrolling, unseen-line
  counts, selection and indexed highlights. Recycled rows advance the history
  origin. Guarded alternate screens keep the primary viewport intact.
- `Checkpoint/` implements a versioned, little-endian envelope containing
  LZFSE blocks, run-encoded attributes, a compact ASCII run, both buffers,
  palette, modes, parser continuation and semantic shell metadata. The 32 MiB
  cap evicts the oldest history first. Both `serializeState()` entry points
  throw `TerminalCheckpointError.encodingFailed` on invalid rows, metadata or
  compression failures, or when the live screens cannot fit. Image data is
  omitted. Restore validates detached buffers before installing them. The guard
  resets the collector's screen baseline on restore. `SemanticShellIntegration.swift`
  exposes tracker fields inside the module for this purpose.
- `CharData.swift` synchronizes the shared atom table. Terminals release
  their own payloads. Color defaults are per-instance, lookup constants are
  immutable, the two customizable bracketed-paste sequences are locked and
  value types used across queues conform to Sendable. Removed the shared dump
  counter and unused color cache.
- Tests cover byte boundaries, response order, 120 Hz concurrent copies,
  checkpoint continuation, full history and view overlays. Release benchmarks
  are opt-in via `AIRTTY_CHECKPOINT_BENCH=1` and `AIRTTY_P203_BENCH=1`.

AirTTY P2-04 (shared cross-platform Metal render kernel, M1 + M2)

- `Package.swift` raises minimum platforms to macOS 15 and iOS 17, declares
  `Sources/SwiftTerm/Apple/Metal/Shaders.metal` as `.process(...)`, removes
  `Resources/Shaders.metal.txt`, and `Apple/Metal/MetalPipelineLibrary.swift`
  loads shaders exclusively via `device.makeDefaultLibrary(bundle: .module)`
  without `MTKView` or runtime compilation.
- `Apple/Metal/GlyphAtlas.swift` is cross-platform (macOS + iOS) and allocates
  replacement textures atomically before mutating live state so allocation
  failures never overwrite textures referenced by in-flight GPU command buffers;
  `beginPass()` bounds resets per pass to prevent single-frame overflow livelock.
- `Apple/Metal/MetalAtlasAndTextureStore.swift` delegates procedural mask
  rasterization directly to shared `ProceduralGlyphRenderer.rasterizeProceduralMask`,
  deleting duplicate custom procedural bitmap code.
- `Concurrency/TerminalRenderInvalidation.swift`, `TerminalRenderFrameTypes.swift`,
  `TerminalGuardPalette.swift`, `TerminalGuardImages.swift` (+ Attachment/Insertion/Relayout),
  `TerminalFrameLineBuilder.swift`, `TerminalRenderSource.swift`, `TerminalStateGuard.swift`,
  `TerminalViewport.swift`, and `TerminalEventCollector.swift` add coalesced wakeups
  (`bind(to:)` / `TerminalRenderBinding`), 16-bit `TerminalFramePalette` snapshots (OSC
  4/10/11/12/104/110/111/112, `installPalette`, reset/restore), independent `TerminalInputAnchor`,
  `TerminalFrameUpdateHint` (erase/DEC 2026/resize-interrupted sync metadata),
  `currentSearchHighlight`, `TerminalAnchoredSelectionRequest`, frame-scoped hot-register
  grapheme/OSC 8 lock-hold optimization, and O(visible) M2 image handoff (Kitty direct +
  Unicode virtual placements, Sixel, iTerm2 inline images) with off-lock release of retired
  image payloads.
- `Apple/Rendering/{Contracts,Model,Scheduling,Metal}/` implements the cross-platform
  three-thread render kernel completely decoupled from AppKit/UIKit/`MTKView`/`TerminalView`:
  `TerminalRowModel` (atlas-independent logical glyph LRU cache, unified ligature cursor-break,
  procedural box/block/Powerline geometry, IME overlay, accessibility contrast/differentiate-
  without-color, `TerminalPresentedSnapshot`), `TerminalFrameScheduler` (adaptive refresh
  rate with 500 ms active window, monotonic cursor blink, bounded non-DEC erase coalescing,
  retry backoff), `TerminalWindowRenderThread` (dedicated per-window `Thread` + `RunLoop` +
  permanent `CFRunLoopSource` + per-pane `CAMetalDisplayLink` with `preferredFrameLatency = 1.0`),
  `TerminalRenderSurface` (generation-gated session isolation, bounded dropped-presentation
  retry for initial/resume swapchain priming, and presentation correlation), and
  `TerminalMetalRenderer` (per-surface in-flight limits, multi-page glyph atlas, byte-budgeted
  M2 image texture cache with optional async decode, shared-path offscreen PNG capture).
- End-to-end integration tests (`TerminalRenderIntegration*.swift`) verify the full
  real-guard pipeline, standalone macOS `NSWindow` and iOS `UIWindow` hosts, cross-platform
  parity, M2 images, and opt-in Release lock/UX benchmarks (`AIRTTY_P203_BENCH=1` / `AIRTTY_P204_BENCH=1`).

The tmux/htop excerpt in `TerminalSliceTests.swift` comes from
[Alacritty's terminal reference recording](https://github.com/alacritty/alacritty/blob/3eb15387addf2861e07fbc02c3aa628725199333/alacritty_terminal/tests/ref/tmux_htop/alacritty.recording)
(bytes 1667 through 2795, Alacritty contributors, MIT license).

    Permission is hereby granted, free of charge, to any
    person obtaining a copy of this software and associated
    documentation files (the "Software"), to deal in the
    Software without restriction, including without
    limitation the rights to use, copy, modify, merge,
    publish, distribute, sublicense, and/or sell copies of
    the Software, and to permit persons to whom the Software
    is furnished to do so, subject to the following
    conditions:

    The above copyright notice and this permission notice
    shall be included in all copies or substantial portions
    of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF
    ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED
    TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
    PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT
    SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
    CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
    OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR
    IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
    DEALINGS IN THE SOFTWARE.
