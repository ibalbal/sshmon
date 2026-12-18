# P2-02b-2 A 段（SwiftTerm 按键编码）· 窄审查（Codex，只读）

工作区 `/Users/y/data/ios/sshmon-wt/p2-02b2` 未提交改动（agy 实现）：`KittyKeyboardEncoder.swift`、`KittyKeyboardProtocol.swift`（修改），新增 `Terminal+KeyEncoding.swift`、`TerminalKeyEvent.swift` 及两份 `TerminalKeyEncoding*Tests.swift`；报告 `docs/refactor/phase-2-evidence/p2-02b2-a-handoff.md`、`-vectors.md`。规格：主仓库 `docs/refactor/dispatch/P2-02b2-agy.md` §2.1、§3.1–3.2、§13 R1，及 `docs/refactor/cards/P2-00-interface.md` 中按键相关条款。

只回答：
1. 编码是否符合规格与 Kitty 键盘协议（各 flags 级别、修饰键、功能键、事件类型、旧式回退）；公开模型是否为 B1 Core `.key` 接线提供足够、无多余的接口。
2. 是否有 P0（输入错发 / 破坏既有按键行为）或 P1（常用程序 vim / tmux / Claude Code 下按键错误）。理论问题与范围外一律 P2 末尾。
结论 APPROVE 或 REJECT（只列 P0/P1，给文件:行与输入→期望→实际）。

只读；不运行 git、不读 `.git`、不改文件、不跑测试。省额度：`rg -n` 定位后读片段；1 页内，中文。
