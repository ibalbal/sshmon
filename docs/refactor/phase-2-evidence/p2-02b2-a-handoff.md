# P2-02b-2 Stage A — Handoff & Verification Report

- **Stage Status**: **独立编码准备完成，等待 B 段**
- **Task**: P2-02b-2 Stage A — SwiftTerm platform-independent key encoding (`P2-00-interface.md` §3.1)
- **Worktree**: `/Users/y/data/ios/sshmon-wt/p2-02b2` (branch `refactor/p2-02b2`)
- **Date**: `2026-12-14`
- **Verified By**: `verifier` (independent of `encoder` and `test-author`)

---

## 1. Stage A Baseline & P2-04 Release Confirmation

- **P2-04 Release Confirmed**: `docs/refactor/cards/P2-04.review.md` records **返工 1 · ✅ 通过** (2026-12-14, including the 10:19 follow-up cold-aligned latency PASS closing all remaining items). P2-04 is no longer listed in `docs/refactor/cards/ACTIVE.md`; all SwiftTerm and keyboard files are released.
- **Zero Active-Card Whitelist Overlap Confirmed**: `docs/refactor/cards/ACTIVE.md` lists only three active cards:
  1. `P2-05B` (`../sshmon-wt/p2-05b`, `docs/refactor/dispatch/P2-05B-agy.md` §3): explicitly forbids `Packages/**`.
  2. `P2-02b-1b-ii` (`../sshmon-wt/p2-02b1b-ii`, `docs/refactor/dispatch/P2-02b1b-ii-agy.md` §1): explicitly forbids `Packages/SwiftTerm/**`.
  3. `P2-09` (`../sshmon-wt/p2-09`, `docs/refactor/cards/P2-09.md`): explicitly forbids `Packages/SwiftTerm/**`.
- **Git Baseline & Cleanliness Verified (Coordinator)**:
  - `git rev-parse --short HEAD` -> `5c6929b` (exit `0`).
  - `git merge-base --is-ancestor 1bd457e HEAD` -> exit `0` (`1bd457e` confirmed in baseline).
  - `git diff --check` -> exit `0` (zero whitespace/conflict errors).
  - `git status --short` -> strictly the 12 whitelisted Stage A files (`2 M` + `10 ??`; zero edits outside §2.1 whitelist; not committed, not pushed, no branch created).
  - Independently, `verifier` captured a pre-edit SHA-1 baseline of all 577 existing `.swift` files across `Packages/SwiftTerm` and `Packages/SSHMonKit` and diffed post-edit SHA-1s, proving **zero modifications outside the 6 whitelisted Swift files** (confirming `MacTerminalView.swift`, `MobileTerminalView*.swift`, `AppleTerminalView.swift`, `Terminal.swift`, `TerminalStateGuard*.swift`, `TerminalEventCollector.swift`, and all of `Packages/SSHMonKit` are byte-for-byte untouched).

---

## 2. Complete File Inventory & Static Audit

| File | Owner | Action | Lines | Limit / Check |
| --- | --- | --- | ---: | --- |
| `Packages/SwiftTerm/Sources/SwiftTerm/KittyKeyboardProtocol.swift` | `encoder` | Modified | 54 | Added `Sendable, Equatable, Hashable` conformances (`K7`) |
| `Packages/SwiftTerm/Sources/SwiftTerm/KittyKeyboardEncoder.swift` | `encoder` | Modified | 1019 | Existing file; aliased `KittyKey`/`KittyFunctionalKey`, fixed `K1`–`K12` & implemented `D1`–`D13` + verifier #9 finding |
| `Packages/SwiftTerm/Sources/SwiftTerm/TerminalKeyEvent.swift` | `encoder` | Created | **176** | <= 500 ✅, no `+Part2` split |
| `Packages/SwiftTerm/Sources/SwiftTerm/Terminal+KeyEncoding.swift` | `encoder` | Created | **22** | <= 500 ✅, no `+Part2` split |
| `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalKeyEncodingTests.swift` | `test-author` | Created | **479** | <= 500 ✅, no `+Part2` split |
| `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalKeyEncodingKittyTests.swift` | `test-author` | Created | **365** | <= 500 ✅, no `+Part2` split |
| `docs/refactor/phase-2-evidence/p2-02b2-a-vectors.md` | `test-author` | Updated | 522 | 281 independent vectors (`V01`–`V281`), 0 `[RULING]` markers remain |
| `docs/refactor/phase-2-evidence/p2-02b2-a-red.log` | `test-author` | Created | 137 | Documents Phase 1 Compile-RED & Phase 2 Executable Behavioral-RED |
| `docs/refactor/phase-2-evidence/p2-02b2-a-keyboard.log` | `verifier` | Created | — | Filtered `TerminalKeyEncoding` GREEN run |
| `docs/refactor/phase-2-evidence/p2-02b2-a-swiftterm.log` | `verifier` | Created | — | Full `SwiftTerm` test suite GREEN run |
| `docs/refactor/phase-2-evidence/p2-02b2-a-kit-build.log` | `verifier` | Created | — | Downstream `SSHMonKit` Swift 6 build GREEN run |
| `docs/refactor/phase-2-evidence/p2-02b2-a-handoff.md` | `verifier` | Created | — | This Stage A handoff document |

### Static Audit Checks (All PASS)
- **Zero Platform UI Imports**: `grep -nE 'import (AppKit|UIKit)|NSEvent|UIKey|@testable'` across all 4 production encoding files and both new test files returned **0 matches**.
- **Zero Sleep / Polling / Encoder-Computed Expectations**: `grep -nE 'sleep|Task\.sleep|usleep|Thread\.sleep|KittyKeyboardEncoder'` across both test files returned **0 matches**; tests import public `SwiftTerm` (no `@testable`) and assert hardcoded byte/ASCII literals derived from VT/xterm/Kitty specs.
- **Line-Count & Structure Discipline**: All 4 new Swift files are <= 500 lines (`176`, `22`, `479`, `365`), with no `+Part2` mechanical splits.
- **Independent Code-Review Finding Caught & Fixed**: During Phase 2 audit (`#9`), `verifier` identified an inconsistency at `KittyKeyboardEncoder.swift:171-172` where `forcesAlternatesCsiU` included `event.shiftedKey != nil` even when `.shift` was not held, causing unshifted plain-text events with `shiftedKey` metadata under `[.disambiguate, .reportAlternates]` to emit a bare `CSI 97 u` instead of `[0x61]`. `@encoder` removed `|| event.shiftedKey != nil` (`#10`) and `@test-author` added a regression assertion in `TerminalKeyEncodingKittyTests.swift:170-174` (`#11`).

---

## 3. Public API Summary (`SwiftTerm`, §3.1)

- `public struct KittyKeyboardFlags: OptionSet, Sendable, Hashable` (`.disambiguate`, `.reportEvents`, `.reportAlternates`, `.reportAllKeys`, `.reportText`, `.knownMask`)
- `public enum KittyKeyboardEventType: Int, Sendable, Equatable, Hashable` (`.press = 1`, `.repeatPress = 2`, `.release = 3`)
- `public struct KittyKeyboardModifiers: OptionSet, Sendable, Hashable` (`.shift`, `.alt`, `.ctrl`, `.super`, `.hyper`, `.meta`, `.capsLock`, `.numLock`)
- `public typealias TerminalKeyModifiers = KittyKeyboardModifiers`
- `public typealias TerminalKeyEventType = KittyKeyboardEventType`
- `public enum TerminalKeyTextKind: Sendable, Equatable, Hashable` (`case normal, composing, imeCommitted`)
- `public enum TerminalFunctionalKey: Sendable, Equatable, Hashable` (111 VT/xterm/Kitty functional keys: arrows, navigation, F1–F35, lock/system, numeric & nav keypad, media/volume, left/right modifiers, ISO level 3/5 shift)
- `public enum TerminalKey: Sendable, Equatable, Hashable` (`case unicode(UInt32)`, `case functional(TerminalFunctionalKey)`, `case none`)
- `public struct TerminalKeyEvent: Sendable, Equatable, Hashable`
  - Properties: `key`, `modifiers`, `eventType`, `text`, `shiftedKey`, `baseLayoutKey`, `textKind`, `backspaceSendsControlH`, computed `isComposing: Bool`
  - `init(key: TerminalKey, modifiers: TerminalKeyModifiers = [], eventType: TerminalKeyEventType = .press, text: String? = nil, shiftedKey: UnicodeScalar? = nil, baseLayoutKey: UnicodeScalar? = nil, textKind: TerminalKeyTextKind = .normal, backspaceSendsControlH: Bool = false)`
- `extension Terminal { public func encode(_ key: TerminalKeyEvent) -> [UInt8] }`
  - Reads `keyboardEnhancementFlags`, `applicationCursor`, `applicationKeypad`, and `modifyOtherKeys` directly from `Terminal`, delegates to `KittyKeyboardEncoder`, returns `[]` for suppressed/unmapped events.
- **Internal Compatibility Layer**: `KittyKey = TerminalKey`, `KittyFunctionalKey = TerminalFunctionalKey`, `KittyKeyEvent`, and `KittyKeyboardEncoder.init(flags:applicationCursor:backspaceSendsControlH:applicationKeypad:modifyOtherKeys:)` defaults preserved so `MacTerminalView.swift` compiles unchanged until P2-05C.

---

## 4. Locked Rulings (`D1`–`D13`) & Fixed Defects (`K1`–`K12`)

### Locked Rulings (`D1`–`D13`)
- **D1**: `backspaceSendsControlH: Bool = false` carried on `TerminalKeyEvent` (keeps §3.1 1-arg `Terminal.encode(_:)` signature and leaves frozen `Terminal.swift` untouched).
- **D2**: Legacy `Ctrl+Backspace` -> `0x08` (`BS`) regardless of `backspaceSendsControlH`; `Alt+Ctrl+Backspace` -> `[0x1B, 0x08]`. *(P2-05C migration note: replaces `MacTerminalView.swift:1689`'s inversion to `0x7F` when `backspaceSendsControlH == true` with unified `0x08`.)*
- **D3**: Legacy `Alt+Left` / `Alt+Right` -> `CSI 1;3D` / `CSI 1;3C`.
- **D4**: `Shift+Enter`: legacy (`flags=[]`, `modifyOtherKeys=0`) -> `[0x0D]`; `modifyOtherKeys >= 1` -> `CSI 27;2;13~`; Kitty `disambiguate`/`reportAllKeys` -> `CSI 13;2u`. *(P2-06C note: iOS toolbar "Shift+Enter" shortcut may remain an explicit view-level `.bytes` override if desired.)*
- **D5**: xterm `modifyOtherKeys` levels `1` & `2` supported when `flags.isEmpty` (matching `MacTerminalView.swift:1602-1647,2208-2239` and `TerminalKeyboardAndTypingTests.swift:162-182`); Kitty flags take precedence when non-empty.
- **D6**: Legacy `Alt+Tab` -> `[0x1B, 0x09]`; `Alt+Shift+Tab` -> `[0x1B, 0x1B, 0x5B, 0x5A]`.
- **D7**: `PageUp` / `PageDown` always encode `CSI 5~` / `CSI 6~` (modified `CSI 5/6;<mod>~`); local scrollback paging stays in UI/Core.
- **D8**: Legacy `F13`–`F35` -> `[]`; legacy lock/media -> `[]`; legacy keypad honors `terminal.applicationKeypad` (`ESC O p..y/M/n/o/j/m/k/l/X` when `true`, ASCII/`CR` when `false`; keypad nav -> standard nav respecting `applicationCursor`).
- **D9**: `.alt` is always semantic Alt/Meta (`optionAsMeta` gating stays in platform views).
- **D10**: Full xterm legacy `Ctrl+<char>` table (`a..z`/`A..Z`->`0x01..0x1A`, Space/`@`/`2`->`0x00`, `[`/`3`->`0x1B`, `\`/`4`->`0x1C`, `]`/`5`->`0x1D`, `^`/`6`/`~`->`0x1E`, `_`/`/`/`7`->`0x1F`, `?`/`8`->`0x7F`); unmapped `Ctrl+0/1/9/-/;` -> `[]`; legacy `Ctrl+Shift` checks `shiftedKey` first (`Ctrl+Shift+-` w/ `'_'` -> `0x1F`, `Ctrl+Shift+/` w/ `'?'` -> `0x7F`, `Ctrl+Shift+a` -> `0x01`).
- **D11**: Legacy `.super` / `.hyper` / `.meta` -> `[]` (never falls back to CSI-u, never leaks raw text).
- **D12**: `reportAlternates` forces CSI-u on shifted/base-layout text keys only when `disambiguate` or `reportAllKeys` is active (`[.disambiguate, .reportAlternates]` + `Shift+a` -> `CSI 97:65;2u`; `[.reportAlternates]` alone -> `"A"`; unshifted text with `shiftedKey` metadata stays `"a"`).
- **D13**: `textKind == .composing` suppresses all non-modifier keys (`[]`), reports pure modifiers only under `reportAllKeys`; `textKind == .imeCommitted` returns `[]` on `.release` or empty/nil text, `CSI 0;;<scalars>u` when `key == .none` under `reportAllKeys + reportText`, otherwise UTF-8 of `text`.

### Fixed Defects (`K1`–`K12`, All Proven RED Before Fixes and GREEN After)
- **K1**: Fixed `repeatPress` dropped/mis-encoded in legacy, non-`reportEvents`, and unmodified Enter/Tab/BS under `disambiguate + reportEvents`.
- **K2**: Fixed legacy `Ctrl+Shift` falling through to CSI-u instead of legacy control bytes.
- **K3**: Removed bogus CSI-u fallback in `encodeNonText` when `!disambiguate`.
- **K4**: Fixed text fast-path modifier check to include `.super`, `.hyper`, `.meta` (`modifiersPreventText`) under `disambiguate`.
- **K5**: Fixed legacy `F3` (`ESC O R`, modified `CSI 1;<mod>R`) while preserving Kitty `F3` (`CSI 13~` / `CSI 13;<mod>~`).
- **K6**: Disabled lock modifier bits (`capsLock`, `numLock`) in legacy mode (`includeLocks = !isLegacyMode`).
- **K7**: Added `Sendable, Equatable, Hashable` to `KittyKeyboardEventType` (and `Hashable` to `KittyKeyboardFlags`/`KittyKeyboardModifiers`).
- **K8**: Guarded `.none` with nil/empty text against emitting bogus `CSI 0 u`.
- **K9**: Added `eventType != .release` guard to IME Enter-with-text and `imeCommitted` paths.
- **K10**: Removed bogus `Ctrl+0/1/9` -> `'0'/'1'/'9'` mapping (now `[]`).
- **K11**: Fixed dead/inconsistent `wantsAlternates` break when `!disambiguate`.
- **K12**: Fixed modified `Enter`/`Tab`/`Backspace` release events under `disambiguate + reportEvents` (now emit `CSI 13;2:3u` / `9;2:3u` / `127;5:3u`, while unmodified release remains `[]`).
- *(Bonus caught in Phase 2 Behavioral-RED)*: Fixed legacy `Alt+<text>` fast-path dropping `0x1B` prefix on `V153`/`V155`/`V156`.

---

## 5. RED-First & GREEN Acceptance Evidence Summary

| Stage / Check | Command | Exit | Result | Evidence Log |
| --- | --- | ---: | --- | --- |
| **Phase 1 Compile-RED** | `swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/p2-02b2-a-swiftterm --filter 'TerminalKeyEncoding'` (pre-API) | `1` | 140× `cannot find 'TerminalKeyEvent'`, 140× `has no member 'encode'` | `docs/refactor/phase-2-evidence/p2-02b2-a-red.log` |
| **Phase 2 Behavioral-RED** | Same command (thin scaffolding delegating to unmodified `KittyKeyboardEncoder`) | `1` | **20 tests, 131 failures (0 unexpected)** proving `K1`–`K6`, `K8`–`K12`, `D5`, `D8`, `D10`, `D11` RED | `docs/refactor/phase-2-evidence/p2-02b2-a-red.log` |
| **§16.1 Cmd 1 (GREEN)** | `EXTERNAL_TOOLCHAINS_DIR=... swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/p2-02b2-a-swiftterm --filter TerminalKeyEncoding` | `0` | **PASS — 20 tests, 0 failures (0 unexpected)** (`TerminalKeyEncodingKittyTests` 8/8, `TerminalKeyEncodingTests` 12/12) | `docs/refactor/phase-2-evidence/p2-02b2-a-keyboard.log` |
| **§16.1 Cmd 2 (GREEN)** | `EXTERNAL_TOOLCHAINS_DIR=... swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/p2-02b2-a-swiftterm` | `0` | **PASS — 225 tests, 7 skipped (opt-in release benchmarks), 0 failures (0 unexpected)** | `docs/refactor/phase-2-evidence/p2-02b2-a-swiftterm.log` |
| **§16.1 Cmd 3 (GREEN)** | `EXTERNAL_TOOLCHAINS_DIR=... swift build --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-02b2-a-kit` | `0` | **PASS — Build complete! (19.02s)** across all `SSHMonKit` targets | `docs/refactor/phase-2-evidence/p2-02b2-a-kit-build.log` |

*(Note: All SwiftPM commands set `EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.fs7MLf`, matching `scripts/test-all.sh:138-142` for Xcode 27 Metal shader compilation.)*

---

## 6. Legacy Platform Encoding Paths Registered for Future Deletion (P2-05C / P2-06C)

Stage A leaves all platform views untouched. When P2-05C (macOS) and P2-06C (iOS/iPadOS) wire views to `TerminalSessionCore.send(.key(TerminalKeyEvent))` / `Terminal.encode(_:)`, the following legacy encoding paths should be migrated and deleted:

1. **`Packages/SwiftTerm/Sources/SwiftTerm/Mac/MacTerminalView.swift`** (for **P2-05C**):
   - `L1389–1460`: `flagsChanged(with:)` pure-modifier Kitty encoding bridge
   - `L1514–1778`: `keyDown(with:)` legacy VT, xterm modified function keys, `modifyOtherKeys` levels 1 & 2 (`L1602–1647`), `Option`-as-Meta (`L1650–1688`), `Ctrl+Backspace` (`L1689`), F1–F12/navigation (`L1720–1778`)
   - `L1780–1953`: `moveUp`/`moveDown`/`moveLeft`/`moveRight`/`home`/`end`/`pageUp`/`pageDown`/`insertNewline`/`insertTab`/`insertBacktab`/`cancelOperation`/`deleteBackward`/`deleteForward` wire-encoding helpers
   - `L1983–2088`: `insertText(_:replacementRange:)` Kitty/legacy dispatch
   - `L2090–2648`: `kittyEncoder()`, `xtermModifiedFunctionSequence` (`L2157–2207`), `modifyOtherKeysPrintableCodepoint` (`L2209–2238`), `KittyKeyEvent` adapters (`L2240–2648`)
2. **`Packages/SwiftTerm/Sources/SwiftTerm/Apple/AppleTerminalView.swift`** (for **P2-05C**):
   - `L2672–2703`: `applyControlToEventCharacters`
   - `L2952–2969`, `L3097–3115`: legacy cursor-key / control encoding helpers
3. **`Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+HardwareKeyboard.swift`** (for **P2-06C**):
   - `L125–200`: `handleHardwareKey(_:)` (`Shift+Enter`, modified arrows, nav/Tab/Esc/Delete, `Ctrl+<char>`, `Option`-as-Meta)
4. **`Packages/SwiftTerm/Sources/SwiftTerm/iOS/MobileTerminalView+TextInput.swift`** (for **P2-06C**):
   - `L274–307`: `insertText(_:)` sticky `Ctrl`/`Alt` control-char & Return encoding
   - `L310–331`: `deleteBackward()` `Ctrl`/`Alt` Backspace encoding
   - `L338–414`: `SpecialKey` / `sendSpecialKey(_:)` manual VT & hardcoded `CSI 13;2u` encoding
5. **`Packages/SwiftTerm/Sources/SwiftTerm/KittyKeyboardEncoder.swift`** (cleanup after **P2-05C**):
   - `L8–19` & `L42–53`: temporary `KittyKey` / `KittyFunctionalKey` typealiases and `KittyKeyEvent` compatibility wrapper once `MacTerminalView.swift` is removed/migrated.

---

## 7. Notes & Open Items for Stage B & Claude

1. **Stage B `TerminalSessionCore` Integration**: Per `P2-00-interface.md` §1 & §3.1, `TerminalSessionCore.send(.key(TerminalKeyEvent))` must encode on the parse queue via `TerminalStateGuard` (reading live terminal modes cleanly alongside parsed output) and return empty `[]` without triggering `scrollToBottomOnInput` (§13.7) or writing to transport.
2. **D2 Migration Note for P2-05C**: `MacTerminalView.swift:1689` previously inverted `Ctrl+Backspace` to `0x7F` when `backspaceSendsControlH == true`. Under locked ruling D2, `Terminal.encode(_:)` consistently emits `0x08` (`BS`) for `Ctrl+Backspace` regardless of `backspaceSendsControlH`.
3. **Coordinator Git Audit Completed**: Verified `HEAD 5c6929b` (ancestor `1bd457e`, exit `0`), `git diff --check` (exit `0`), and `git status --short` (only the 12 whitelisted Stage A files; uncommitted, parked in worktree `/Users/y/data/ios/sshmon-wt/p2-02b2`).
4. **No Open Stage A Blockers**: All §3.1 API requirements, locked rulings `D1`–`D13`, defect fixes `K1`–`K12`, RED-first evidence, and all 3 §16.1 acceptance runs pass with zero findings remaining.

## Codex fix1

2026-12-18 · 本节取代上文与本次修复冲突的结论（含 §7 第 2 项）。改动限 SwiftTerm 的 `KittyKeyboardEncoder.swift`、`TerminalKeyEncodingKittyTests.swift` 和 `TerminalKeyEncodingTests.swift`，公开接口未变。

| 审查项 | RED 旧值及原因 → GREEN（字节用十六进制） |
| --- | --- |
| P0 [抬键](https://sw.kovidgoyal.net/kitty/keyboard-protocol/#report-event-types) | flags=3 时旧断言把带修饰键的按下规则套在抬键上，误发三条 CSI u。Shift+Enter、Shift+Tab、Ctrl+Backspace 抬键均改为 `[]`，这三键须同时开启 reportAllKeys 和 reportEvents 才报抬键。 |
| P0 [Ctrl+Shift+C](https://sw.kovidgoyal.net/kitty/keyboard-protocol/#legacy-text-keys) | 派工单的数值 2 是 reportEvents，disambiguate 是 1。2 下误走 Ctrl+C 映射，按下 `03`、抬键 `[]`。Ctrl+Shift 超出 Kitty 旧式文本组合，现发 `ESC[99;6u`、`ESC[99;6:3u`。1 下按下也验证通过。flags=0 保留原 xterm 组合键行为。 |
| P1 [备用键](https://sw.kovidgoyal.net/kitty/keyboard-protocol/#report-alternate-keys) | 删除备用键强制转义分支。flags=5 下 Shift+A 从 `ESC[97:65;2u` 改为 `41`，带 baseLayoutKey 的普通文本同样保留 UTF-8。仅已转义事件附加备用键。 |
| P1 [Ctrl 映射](https://sw.kovidgoyal.net/kitty/keyboard-protocol/#legacy-ctrl-mapping-of-ascii-keys) | 旧断言将保留原字节误作丢弃。Ctrl+0/1/9 从 `[]` 改为 `30/31/39`，表外 ASCII 如 - 和 ; 保留 `2D/3B`，2–8 的控制码不变。 |
| P1 退格 | 旧逻辑令 Ctrl 恒发 `08`，与启用 Control-H 后的普通退格重合。按只读参照 `Sources/SwiftTerm/Mac/MacTerminalView.swift:1689`，Ctrl 反转普通退格，启用时发 `7F`，关闭时发 `08`，Alt 保留 ESC 前缀。 |

先改两份测试，后改编码器。沿用 §16.1 的 Metal 工具链环境，设置 `CLANG_MODULE_CACHE_PATH=$PWD/.build/spm-module-cache`。运行 `swift test --disable-sandbox --package-path Packages/SwiftTerm --scratch-path .build/p2-02b2-a-swiftterm --filter TerminalKeyEncoding`，RED 20 项中 14 个断言失败（依表序 3/2/2/5/2，退出 1），GREEN 20 项零失败（退出 0）。去掉过滤参数跑全量一次，225 项、跳过 7 项、零失败（退出 0）。本地日志在 `.build/p2-02b2-a-fix1-{red,green,all}.log`。五项均已完成。
