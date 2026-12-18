**REJECT**

公开模型满足 B1 Core `.key` 接线需求，无阻塞性接口缺失或冗余。编码存在以下问题。

| 级别 | 文件:行 | 输入 → 期望 → 实际 |
|---|---|---|
| P0 | `KittyKeyboardEncoder.swift:252–258` | `flags=3`，保持 Shift 松开 Enter → `[]` → `ESC[13;2:3u`。Shift+Tab、Ctrl+Backspace 同样多发抬键。旧版明确抑制，现有测试 122–124 行反向固化。[协议](https://sw.kovidgoyal.net/kitty/keyboard-protocol/#report-event-types) |
| P0 | `KittyKeyboardEncoder.swift:206–207,548–561` | `flags=2`，Ctrl+Shift+C → `ESC[99;6u` → `03`。原本独立的组合键变成 Ctrl+C，可能中断前台进程。[协议](https://sw.kovidgoyal.net/kitty/keyboard-protocol/#legacy-text-keys) |
| P1 | `KittyKeyboardEncoder.swift:171–175` | `flags=5`，Shift+A，`text="A"` → `41` → `ESC[97:65;2u`。`reportAlternates` 只能补充已转义事件，D12 错误改变普通文本编码。[协议](https://sw.kovidgoyal.net/kitty/keyboard-protocol/#report-alternate-keys) |
| P1 | `KittyKeyboardEncoder.swift:557–559,587–604` | 旧式回退 Ctrl+0 / 1 / 9 → `30` / `31` / `39` → 均为 `[]`。K10 删除了协议明确要求保留的映射。[协议](https://sw.kovidgoyal.net/kitty/keyboard-protocol/#legacy-ctrl-mapping-of-ascii-keys) |
| P1 | `KittyKeyboardEncoder.swift:620–623` | 旧式模式，`backspaceSendsControlH=true`，Ctrl+Backspace → `7F` → `08`。与 `MacTerminalView.swift:1689` 既有行为冲突，普通退格与组合退格失去区分。 |

以上为只读静态审查，未运行测试。