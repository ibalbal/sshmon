你是 Codex（AirTTY 重构执行代理），在 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1a` 修 **P2-02b-1a 最后 1 项（N2 结算竞态）**。只改这一处及其测试；不 commit、不 push；不进入主工作区（只读 `/Users/y/data/ios/sshmon/docs/refactor/`）。

依据：`/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-02b1a-r3review-codex.last.md` 第二节。`AirTTYPTYActivity.swift` 中补发写任务成功（`.sent`）与外层 `flushHandoffLocked` 恢复记账之间，读任务可先进入 `acceptHostExit → beginStop → settleHandoff`，把已写出的块计为丢弃（应为 `.flushed(1)` + `.discarded(5)`，实际 `.discarded(6)`）。

**修法**：写出结果的记账必须与写完成在同一个 actor 片段内原子发生，`settleHandoff` 永远看到准确的「已写出 / 未写出」。做法二选一，取更简单者：
- 写任务完成后、返回外层前，在 actor 上直接 `retireFirst` 并累加 `flushedBytes`（外层只读结果，不再重复记账）；或
- activity 记录「在途块」，`settleHandoff` 遇到在途块时等待该写的结果（写本身已有有界超时），再按实际结果结算。
不得引入第二套结算路径；已结算的字节在补发恢复后不得重复交付。

**必测**：确定性屏障复现上述时序——第一块 `wire.write` 已成功返回、外层记账尚未恢复时，注入宿主 exit（以及上游错误、升级各一）→ 断言反馈恰好为 `.flushed(1)` 与 `.discarded(5)`，各一次，之后反馈流结束；再覆盖「第一块写失败」得到 `.discarded(6)`。

**验收**：`swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-02b1a-spm`；原卡 TSan 命令；`./scripts/test-all.sh` 结论 PASS（direct）。在 `docs/refactor/cards/P2-02.result.md` 末尾追加「2b-1a 返工 4（N2 结算）」：改了哪个函数、测试名、结果；证据 `docs/refactor/phase-2-evidence/p2-02b1a-r4-*`。
