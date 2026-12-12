## 续跑说明（第 3 次续跑，2026-12-12。前三次执行都因 Codex 额度用完而中断）

你是同一张卡的续跑。前几次已经完成了大部分，改动还在工作区里，没有提交。P2-02a 已提交（702b0c8）；P2-03 正在同一工作区返工，只改 `Packages/SwiftTerm/**`。

1. 先读 `docs/refactor/cards/P2-01.progress.md`（尤其「续跑清点（第 2 次）」），再运行 `git status --short` 和 `git diff`，清点本卡负责的目录：
   `mesh/ptyhost/`、`mesh/connsvc/`、`mesh/conn/`、`mesh/proto/`、`mesh/netd/`、`mesh/cmd/`、`Packages/SSHMonKit/Sources/SSHMonCore/Connection/`、`Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeConnectionService.swift`、`Packages/SSHMonKit/Tests/SSHMonCoreTests/Connection*.swift`，以及 `App/` 中为编译而补的 switch 分支。
2. 在 progress 开头追加「续跑清点（第 3 次）」，列出已完成、半成品和未开始的部分。上次记录的剩余项是：G 组测试（重绘次数、交互与退出边界）、两份旧 netd 测试的原生验证、独立进程被杀的真实演示日志、完整验收、删除清单与 `P2-01.result.md`。
3. **只补完没做完的部分，不要重做，也不要推翻已有的改动**；发现已有改动有错就修正，并在 progress 中说明。
4. **本次额外允许**修改 `App/Tests/SSHMonAppTests/AirTTYNetdKillTests.swift` 中因本卡行为变化而过时的断言：第 92 行附近断言远端会话 `ptySessionID` 为空、第 105 行附近断言 `daemonRestarting` 期间远端不接受输入。远端会话现由 netd 托管，应改为断言托管 ID 存在，以及按 P1 Q40 排队输入的行为。只改这些断言，在结果中逐条列出。
5. 不碰 `Packages/SwiftTerm/**`、`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**`。
6. 其余要求、验收、硬性规则完全按下面的原卡执行。验收须跑 `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR=$PWD/.build/p1-05ctr2/fixtures ./scripts/test-all.sh`。做完后按原卡写 result 文件。

---

