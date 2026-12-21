# P2-02b-2 A 段 · fix1（Codex）

审查原文：主仓库 `docs/refactor/dispatch/P2-02b2-A-review-codex.last.md`（REJECT：2 P0 + 3 P1，均为 Kitty 键盘协议偏差）。工作区 `/Users/y/data/ios/sshmon-wt/p2-02b2`，只改 `Packages/SwiftTerm` 中 A 段文件（`KittyKeyboardEncoder.swift`、`KittyKeyboardProtocol.swift`、`Terminal+KeyEncoding.swift`、`TerminalKeyEvent.swift`）及两份 `TerminalKeyEncoding*Tests.swift`。不运行 git、不读 `.git`、不 commit；不改系统网络配置。

以 Kitty 键盘协议原文为准（审查给出的各节链接），逐项修正；**测试中固化了错误行为的断言（如 122–124 行）改为协议正确值**，并说明原值为何错误：
1. P0 Enter / Tab / Backspace 在未开 `reportAllKeysAsEscapeCodes` 时不得发送抬键（release）事件。
2. P0 `flags=2`（disambiguate）下 Ctrl+Shift+C 等必须转义为 CSI u，不得退化成旧式控制字符。
3. P1 `reportAlternates` 只在事件本身已需转义时补充备用键，不得改变普通文本（Shift+A 仍发 `A`）。
4. P1 旧式回退保留 Ctrl+0..9 等协议规定的 ASCII 控制映射。
5. P1 旧式模式 Ctrl+Backspace 与普通 Backspace 区分，与 `App/macOS/.../MacTerminalView.swift:1689` 既有行为一致（只读参照，不改 App）。
每项先 RED（审查给出的输入→期望）后 GREEN；跑 SwiftTerm 按键编码测试与 SwiftTerm 全量一次。

省额度：只读相关片段，不通读大文件；报告 1 页追加到 `docs/refactor/phase-2-evidence/p2-02b2-a-handoff.md` 末尾「Codex fix1」小节后停止。
