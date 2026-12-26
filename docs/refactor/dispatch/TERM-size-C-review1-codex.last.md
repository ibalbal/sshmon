**Verdict: REQUEST_CHANGES**

**P0: 0 | P1: 7 | P2: 3**

Reviewed against `e2035609`, the working-tree diff, all five new Swift files, §三 of the final specifications, the repository rules, and the Apple design skill. No files were modified.

The geometry implementation is broadly sound. The blocking defects concern gesture ownership, viewport state consistency, input visibility, and compact-screen layout.

## P1 — Required changes

### 1. Simultaneous pinch and two-finger pan can restart inertia after pinch ends

**Locations**
- `MobileTerminalView+ViewportTransform.swift:193–196,223–237,282–288`
- `MobileTerminalSessionCoreBridge+Viewport.swift:238–245,262`
- `MobileTerminalView+SelectionAndSearch.swift:73–79`

**Counterexample**

1. Start a two-finger pan.
2. Begin a simultaneous pinch and exceed the `0.08` threshold.
3. The pan correctly yields during `.changed`.
4. UIKit delivers pinch `.ended` before pan `.ended`.
5. The pan handler reads the now-ended pinch recognizer and substitutes `1.0`.
6. Residual velocity exceeding 45 pt/s starts kinetic viewport panning.

The canvas moves after the pinch finishes, violating the zero-rebound requirement.

There is also a second ownership conflict. The bridge explicitly sets interactive gesture activity to `false` when pinch ends, even if the two-finger pan remains active. The view's deduplicated activity reporter can consequently disagree with the bridge.

**Structural fix**

Use one gesture-session owner that records which recognizer owns the interaction. Once pinch takes ownership, suppress pan inertia until the entire multitouch interaction terminates. Derive interactive activity exclusively from the aggregate gesture and inertia state. Remove the bridge's independent gesture-activity transitions.

### 2. Manual zoom can fall below the 5 pt floor after keyboard font changes

**Locations**
- `App/iOS/MobileTerminalSessionController.swift:382–401`
- `App/iOS/Terminal/MobileTerminalSessionCoreBridge+Viewport.swift:30–42,86–99`
- `Packages/SwiftTerm/Sources/SwiftTerm/Apple/Rendering/Contracts/TerminalViewportTransform.swift:90–93`

**Counterexample**

With a 16 pt font, pinch to the minimum manual scale of `5 / 16 = 0.3125`. Press Cmd− repeatedly until the font reaches 12 pt.

The layout reconciliation retains `0.3125`, producing an effective display size of **3.75 pt**. The shared transform deliberately accepts manual scales below the automatic minimum, so it cannot recover the iOS-specific floor.

Cmd+0 clears the override, but Cmd− does not preserve its invariant.

**Structural fix**

Make the bridge's canonical viewport calculation normalize manual scale against the current effective font on every geometry change, including keyboard shortcuts, appearance changes, rotation, and restoration. Recompute legal pan bounds from that normalized scale.

### 3. Vertical alternate-screen scrolling loses its residual delta

**Locations**
- `MobileTerminalView+SelectionAndSearch.swift:187–201,213–227,283–298`

**Counterexample**

Use a writable alternate-screen application with mouse reporting disabled and an oversized grid.

A vertical drag selects `.viewportPan` because `interactionContext.isAlternateScreen && tf.canPan` is true. Once the canvas reaches its vertical boundary, `.viewportPan` discards the remaining movement.

The alternate-screen arrow-key handler is never reached. This also occurs when only horizontal overflow exists and the canvas cannot consume any vertical motion.

**Structural fix**

Centralize vertical delta consumption independently of the initial horizontal gesture classification. Consume available viewport movement first, then route the residual to scrollback or the writable alternate-screen handler. Read-only sessions must continue discarding remote-bound residuals.

### 4. Hardware keyboard and paste paths bypass cursor reveal

**Locations**
- `MobileTerminalView+TextInput.swift:236–238,376–378`
- `MobileTerminalView+HardwareKeyboard.swift:147–166,173–209`
- `MobileTerminalSessionCoreBridge.swift:299–305,324–327,345`
- `MobileTerminalView+ViewportTransform.swift:126–148`

**Counterexample**

Pan away from the cursor in an oversized writable session, then press a hardware arrow key or paste from the clipboard.

Hardware functional keys call `emitKey` directly. Paste calls `didRequestPaste` directly. Neither passes through the four newly instrumented text-input entry points.

Additionally, the current reveal implementation reads the snapshot before remote cursor movement occurs. A key that moves a visible cursor beyond the viewport can leave the resulting cursor invisible because snapshot presentation never performs the pending reveal.

**Structural fix**

Centralize cursor reveal around accepted input and cursor movement. Apply it using the resulting presented cursor geometry, including hardware functional keys, confirmed paste, and IME composition. Preserve manual browsing when unrelated remote output arrives.

For multiline paste, initiate reveal after confirmation and successful input admission.

### 5. Cursor reveal mixes an old presented snapshot with the latest live transform

**Locations**
- `MobileTerminalView+ViewportTransform.swift:36–72,101–121,126–148`
- `MobileTerminalViewportGeometry.swift:180–211`

**Counterexample**

Suppose the presented cursor requires an additional 100 pt of horizontal pan.

1. The first input advances the live pan by 100 pt.
2. Before Metal presents the updated frame, another input arrives.
3. `logicalInsertionRect` still returns the old off-screen rectangle.
4. `panOffsetToRevealRect` adds another 100 pt to the already-updated live transform.

The second input can overshoot the cursor. During rapid typing, repeated stale calculations can move the viewport substantially beyond its minimal reveal position.

The same mixed-generation issue exists when `viewportTransform` prefers presented cell metrics while using the latest applied drawable size and transform.

**Structural fix**

Calculate reveal from a coherent geometry generation. Convert the logical cursor through its snapshot transform into grid space, then project it through the current canonical transform. Repeated reveal requests for the same cursor must be idempotent.

### 6. Selection handle drawing does not actually follow scaled cell height

**Locations**
- `MobileTerminalViewportGeometry.swift:115–147`
- `MobileTerminalView+SearchAndText.swift:37–50,135–155`
- `MobileTerminalViewportGeometryTests.swift:190–211`

**Counterexample**

At 0.5× scaling, a 16 pt row becomes 8 pt high. The geometry correctly provides a 44 pt touch frame.

However, `MobileSelectionHandleView.draw(_:)` derives its stem length from that 44 pt frame:

```swift
bounds.height - knobCenterY - 4.0
```

This produces a 30.5 pt stem. An 8 pt row and a 16 pt row therefore receive the same drawn stem length.

The new tests verify the outer hit frame and one aligned endpoint. They never verify the rendered stem or knob geometry.

**Structural fix**

Separate visual geometry from touch geometry. Have the geometry owner return scaled stem and knob coordinates alongside the minimum 44×44 pt hit frame. Draw using the visual coordinates, with the outer frame reserved for interaction.

### 7. Compact mismatch header can overflow the screen and hide actions

**Locations**
- `App/iOS/Terminal/TerminalSessionStateControls.swift:42–56,89–116`
- `App/iOS/Testing/MobileTerminalViewportScalingTests.swift:466–489`

**Counterexample**

On a 390 pt iPhone, open an observer session with a long controller name, a route badge, and manual zoom enabled.

The compact fallback places all of these in one horizontal row:

- Route badge
- `远端尺寸 160×48（由 … 控制）`
- `适应屏幕`
- `接管控制`

Every substantive element has `.fixedSize(horizontal: true, vertical: false)`. The status is also single-line. The final `ViewThatFits` candidate has no narrower alternative, so sufficiently long device names force content beyond the available width.

The existing iPad-only size check cannot detect this.

**Structural fix**

Provide a genuinely adaptive compact layout. Allow the status to wrap and place actions on a separate row when necessary. Preserve both action targets and full accessible status text. Cover narrow Split View widths and large non-accessibility Dynamic Type sizes.

**Apple design severity: High.** See the local HIG references `typography.md` on adjusting layout at large font sizes and `buttons.md` on making buttons easy to use.

## P2 — Architecture and verification

### 8. View and bridge retain independently mutable viewport state

**Locations**
- `MobileTerminalView.swift:225–257`
- `MobileTerminalView+ViewportTransform.swift:81–86,117–120`
- `MobileTerminalSessionCoreBridge+Viewport.swift:9–114,144–164,266–286`

**Counterexample**

`bind` and `unbindRenderSource` clear the view's cached manual scale and pan without clearing the bridge's presentation. The transform notification subsequently determines manual-zoom activity from the bridge's retained value.

This permits a view reporting automatic fit while its controller still reports manual zoom. A later presentation application can restore the old override.

The current controller normally allocates and binds its own host once, which limits exposure in ordinary navigation. The inconsistency remains in the host's public binding lifecycle.

The bridge also duplicates nearly identical automatic-fit and clamping calculations between layout changes and grid changes.

**Structural fix**

Keep canonical manual scale and pan in the bridge. Give the view an immutable applied projection and route binding resets through the owner. Consolidate grid and layout reconciliation into one viewport calculation.

### 9. The acceptance tests do not exercise several advertised behaviors

**Locations**
- `App/iOS/Testing/MobileTerminalViewportScalingTests.swift:270–313,353–379,398–416,472–489`

**Counterexamples**

- The writable TUI test promotes the observer and immediately exercises two-finger pan. It never verifies a writable one-finger mouse drag.
- The pinch-yield test supplies a numeric pinch scale directly to the pan handler. It never runs simultaneous recognizer lifecycles or nonzero ending velocity.
- The paging assertions call geometry methods without presenting the actual `TabView(.page)`.
- The IME test validates `caretRect`, but does not establish the required `firstRect` and scaled hit-testing tolerance at the UIKit boundary.
- The header test invokes `obsDriver.resetViewportZoom()` directly, then discards `resetInvoked`. A disconnected reset button would still pass.
- The takeover callback is supplied but never invoked.

**Structural fix**

Exercise actual action dispatch and gesture ownership transitions. Add deterministic cases for both recognizer ending orders, writable mouse writes, Cmd− at the manual floor, repeated reveal before presentation, and narrow header fitting. Verify the real paging container with integration evidence.

### 10. Four existing test files exceed the literal §三 C.1 whitelist

**Locations**
- `App/iOS/Testing/MobileIOSFeatureVerificationSuite+RecoveryUIAndParityTests.swift:49`
- `App/iOS/Testing/MobileIOSFeatureVerificationSuite+SessionContractTests.swift:62`
- `App/iOS/Testing/MobileIOSFeatureVerificationSuite.swift:404`
- `App/iOS/Testing/MobileTerminalSessionControllerTests.swift:342`

**Counterexample**

The specification explicitly lists 17 whitelist entries. These four existing test files were also modified.

The protocol-double migrations and suite registration appear technically justified, but the repository rules require explicit resolution when the structural implementation needs additional files.

**Structural fix**

Record the whitelist expansion and its rationale in the task contract or coordinator decision. Retain necessary protocol migrations and test registration.

## Checks that passed

| Check | Result |
|---|---|
| Base revision | `e2035609` confirmed |
| Forbidden directory modifications | None |
| Modified/new Swift files | 27 |
| Maximum Swift file length | 493 lines |
| Deleted `physicalPixels(for:)` callers | Zero |
| Old unscaled handle alignment | Removed |
| Automatic 9 pt geometry floor | Correct |
| Manual pinch 5 pt geometry floor | Correct during pinch |
| Anchor preservation and pan clamping | Correct in geometry calculation |
| Read-only gesture mouse/wheel suppression | Correct |
| SGR-Pixel coordinate routing | Uses presented snapshot |
| Scaled scrollback pixel conversion | Present |
| Reduce Motion inertia guards | Present |
| VoiceOver transform cache key | Present |
| Observable remote grid projection | Core is `@Observable` |
| Observable local capacity, zoom and paging projections | Present |
| Takeover and reset production callbacks | Connected |
| Associated objects, swizzling, production `ForTesting` additions | None found |
| Added `try?`, empty catches, `Task.yield()` or `Task.sleep` loops | None found |

The observer and constrained-writable banner strings are implemented correctly in the presentation layer. The read-only mouse guard also correctly accounts for history-only state.

## Verification limitations

The sandbox is read-only. The unwired-hook script's shell wrapper failed because its heredoc requires a temporary file. I ran its unchanged Python scanning body through a read-only pipe instead.

```text
PASS: All non-allowlisted optional hooks are wired
(150 scanned, 138 wired, 12 allowlisted across 796 files).
```

I did not run builds, simulator tests, or the dual-track acceptance gates. Actual UIKit gesture arbitration, rendered contrast, and the 1210 pt iPad header measurement remain unverified at runtime.

**Approval condition:** Resolve the seven P1 findings and provide deterministic evidence covering the missing interaction cases. The current implementation does not satisfy the zero-rebound, minimum-font, cursor-visibility, scaled-handle, or compact-layout requirements.