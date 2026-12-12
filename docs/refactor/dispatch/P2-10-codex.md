你是 Codex，执行 AirTTY 重构任务 **P2-10：门禁升级**。任务卡全文见 `docs/refactor/cards/P2-10.md`，以它为准；先读 `AGENTS.md`、`docs/refactor/PLAN.md` §1。

**执行方说明**
- HEAD 为本卡的派发提交。不要 commit。
- 允许修改：`scripts/test-all.sh`、`scripts/build-netd-fixture.sh`、新增 `scripts/test-all-*.sh` 或 `scripts/lib/*`（步骤执行器、summary、必跑清单等，按职责拆分）；`docs/refactor/cards/P2-10.progress.md`、`P2-10.result.md`；`docs/refactor/phase-2-evidence/p2-10-*`。
- **不得修改**任何生产代码、任何已有测试、`AGENTS.md`、契约与其他任务卡。若必须改测试才能识别必跑用例，停下写进 progress 的「质询」，改用解析测试输出 / `.xcresult` 的方式。
- 构建目录与隔离副本都放在 `.build/` 下（`git worktree add .build/p2-10-wt-<名>`），验收后 `git worktree remove`。
- 正式运行需要真实 Unix socket 与 xcodebuild，在沙箱外执行。
- 不修改系统网络配置；脚本只写 `.build/`。

**交付**：按卡片「证据」一节提交 summary 样本与 `P2-10.result.md`（做了什么、删了什么、各步耗时、跳过项清单、哪些步骤可并行、未完成项）。
