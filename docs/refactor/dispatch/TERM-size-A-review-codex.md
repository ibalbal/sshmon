# 对抗代码审查（只读，省额度，≤ 30 行）：TERM-size-A 实现

审查对象：工作树 `/Users/y/data/ios/sshmon-wt/term-size-a`（分支 `refactor/term-size-a`）中的全部未提交改动（`git diff` 及新增文件 `mesh/ptyhost/size*.go`、`mesh/proto/pty_output_size_test.go`），以及交付报告 `docs/refactor/cards/TERM-size-A.result.md`。

对照规格：
- `/Users/y/data/ios/sshmon/docs/refactor/cards/TERM-size-contract.md`
- `/Users/y/data/ios/sshmon/.build/grok-tools/TERM-size-A.md`
- `/Users/y/data/ios/sshmon/docs/refactor/cards/AGY-CODE-RULES.md`（杜绝补丁、单一所有者、锁安全）
- `/Users/y/data/ios/sshmon/docs/refactor/dispatch/TERM-size-A-card-codex.last.md`（注意：契约已裁定不追求「逐字节按产生时尺寸」，终点线 = 本机终端）

请重点对抗核查：
1. 唯一提交入口 `Session.CommitSize`、锁顺序（`sizeMu` 与 `s.mu` 及句柄锁）、竞态与失真窗口（含 `AttachStream`、`inputResize`、`claim_control`、`refreshPending`、SSH 握手与重连 `h.leg`/`h.applied`/`h.size`/`leg.start`/`ReplaceShell` 顺序、Windows 截断与 `AppliedPTYSize`）。
2. `pump.go` / `size.go` 边界语义：首次附着、静默期冷恢复 / 旁观附着（`cursor == s.totalBytes`）、同偏移多次变化、溢出重置顺序、代次与尺寸同偏移顺序、环形缓冲淘汰、PEER_PTY 跨 leg 重附着。
3. `TERM-size-A.result.md`「质询」里的全部取舍是否合理或构成补丁（`AppliedPTYSize` 类型断言、无输出退出不发创建尺寸、`leg.start` 失败后保留尺寸边界、19 份 golden / `WIRE.md` 边界）。
4. 测试是否真正覆盖契约与反例，有无放宽断言或缺失的关键用例。

按 P0 / P1 / P2 输出具体 `文件:行` 与结论（APPROVE / REJECT）。不要改文件，中文。
