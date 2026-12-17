# P2-09 契约 v2 · 修复轮复审（Codex，只读）

你上次复审（`dispatch/P2-09-pull-review-codex.last.md`）REJECT：P0-1…P0-4、P1-A…P1-H。修复卡 `dispatch/P2-09-pull-fix1-codex.md`（结构性修法）已完成。请**只审本轮修复**，判断各项是否闭合、有无新引入的 P0/P1。只读：不修改文件、不运行 git、不读 `.git`。

**省额度（用户要求，务必遵守）**：先读修复卡和报告（worktree `docs/refactor/phase-2-evidence/p2-09-pull-fix1-go.md`、`p2-09-pull-fix1-swift.md`，含末尾「门禁回归修复」「账号代次与 provider」两节），再 `rg -n` 定位、按行号读片段；不通读大文件、不重复读；最多跑少量定向 `go test -run` / `swift test --filter`，不跑全量（主代理已跑最终代码：direct `.build/test-all/20261217-210643-77507`、mas `20261217-211914-5952` 均无标记 PASS）。报告 1–2 页。

补充事实：
- 主代理直接修改了 `mesh/connsvc/openssh/known_hosts_test.go:166`（测试服务器截止 5 s→30 s 安全网）和 gofmt 了 `stderr_stream.go`。
- 账号代次：`AdvanceAccount` 现在关闭旧代 provider 流，Swift 依 SSE 自动重连按当前代次重登记，删除了 MAS 启动等待。
- SwiftTerm 间歇性 SIGTRAP 已登记 BACKLOG（P2-09 未改 SwiftTerm）。

请回答：
1. P0-1…P0-4、P1-A…P1-H 逐项：已闭合 / 未闭合（文件:行 + 触发场景）。
2. 修复是否结构性（统一机制），有无改成逐窗口补丁；有无新旧并存、兼容分支或假按钮。
3. 本轮新引入的 P0 / P1。
4. 结论：APPROVE（P2-09 R1+R2 完成，可进入 R3/R4）或 REJECT（只列必须修的项；P2 及以下标为可入 BACKLOG）。中文，结论在前。
