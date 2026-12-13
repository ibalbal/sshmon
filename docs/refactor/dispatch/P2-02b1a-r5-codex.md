你是 Codex（AirTTY 重构执行代理），在 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1a` 处理 **P2-02b-1a 合入前最后一个偶发失败**。只改与它相关的代码与测试；不 commit、不 push；不进入主工作区（只读 `/Users/y/data/ios/sshmon/docs/refactor/`）。

现象（`docs/refactor/phase-2-evidence/p2-02b1a-r4-spm-first.log:1181–1184`）：`ConnectionPTYSessionsTests.testHandoffImmediateExitErrorEOFAndUnwritableAdoptDiscardExactlyOnce` 的 immediateEOF 分支偶发：
1. 写入 `pending-5` 后，先收到第二次 `.attached`（恢复已完成），而不是预期的 `.queued(9)`；
2. 随后事件为 `controlChanged, replayEnded, daemonRestarting, queued(9), ended(nil,nil)`：**已排队的 9 字节在结束前没有任何最终处置**（没有 `.discarded(9)` 也没有 `.flushed`）。

要求：
1. 先用重复运行（例如 `--filter` 该用例循环 200 次，或加确定性屏障）稳定复现，判断第 2 点是生产代码缺陷还是测试时序假设错误。
2. 生产语义按契约 §2「2b-1a 阻断修复补定」第 3、4、8 条：已接纳（`.queued`）的输入在 `.ended` 之前必须恰好一次最终处置；`detach()` 视为消费者主动结束附着——若当时仍有排队输入，统一在 `.ended` 前交付一次 `.discarded(bytes:)`，**与时序无关**（若你判断契约在 detach 时另有规定，以契约原文为准并在结果中引用行号）。修复生产代码使该性质在任何交错下成立。
3. 测试改为用屏障固定「写入先于恢复」与「恢复先于写入」两种顺序，各自断言恰好一次处置；不得放宽断言。
4. 修复后该用例循环 200 次全部通过（给出命令与计数），并跑 `swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-02b1a-spm`、原卡 TSan 命令、`./scripts/test-all.sh`（direct，须 PASS）。

在 `docs/refactor/cards/P2-02.result.md` 末尾追加「2b-1a 返工 5（偶发失败）」：根因、改了什么、测试名、循环结果；证据 `docs/refactor/phase-2-evidence/p2-02b1a-r5-*`。另一个偶发 `testDetectAllRunsParallelHandlesEnvNodeShebangAndConfigDirs` 与本卡无关，不处理。
