## 05C-A · 返工 1（agy，worktree `sshmon-wt/p2-05c-a`）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 在当前未提交的改动上继续。所有命令都在前台运行，加 `timeout 1200`，不要在后台运行任何命令。不要执行 kill / pkill，不要读 `.git`，不要运行 git。

### P1（Claude 读代码发现）：删除了两项用户正在用的功能
- **问题**：`MacFindBarView` 删掉了「全词」选项，也删掉了 `TerminalSearchTickBarView`（滚动条上的匹配位置刻度）。
- **它们原本都在工作**：
  - 旧 `SearchEngine.swift:293` 实现了 wholeWord；
  - 旧 `MacTerminalView.swift:2892` 接入了刻度条，`TerminalGraphicsLigaturesAndSearchTests.swift:295` 有对应测试。
- 「零假按钮」的意思是：后端没有的能力要先补后端，而不是把用户已有的功能删掉。迁移不能让功能退化。
- **修法**：两项都在 Core 侧补齐能力，视图通过接口接入。
  1. `TerminalSearchQuery` 增加 `wholeWord`，默认 false。`TerminalSessionSearchEngine`（`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionSearch.swift`）的 plain 和 regex 两条路径都要支持全词，判定规则与旧 `SearchEngine.isWholeWord` 一致。
  2. `TerminalSearchSummary` 增加匹配所在的绝对行号列表，供刻度条使用；有上限，与 `truncated` 语义一致。
  3. `MacFindBarView` 恢复「全词」选项，恢复刻度条，数据都来自 Core 的结果。
- 本块因此获准编辑 `TerminalSessionSearch.swift` 及其测试。iOS 侧只读这两个新字段，有默认值，不用改。
- 测试：
  - 全词：plain 和 regex 下，命中与不命中各一例；
  - 刻度：summary 的行号与匹配一一对应，截断时 `truncated` 为 true；
  - 将旧测试 `TerminalGraphicsLigaturesAndSearchTests.swift:295` 的断言迁移到新视图。

### 观察项 #2（渲染同会话重绑清掉了 clearing 标志）
记入 BACKLOG，定为 P2，本块不处理。

跑 SwiftTerm 全量、SSHMonCore 搜索相关测试和 `scripts/check-unwired-hooks.sh`。在报告末尾追加「返工 1」，然后停止。
