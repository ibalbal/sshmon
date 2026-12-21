# P2-02b-2 B1 · 收尾 fix2（Codex，用户 2026-12-21 指定 B1 由 Codex 收尾）

工作区 `/Users/y/data/ios/sshmon-wt/p2-02b2`；规则同 `P2-02b2-B1-codex.md`（不运行 git、不读 `.git`、不 commit、不跑 test-all、不改系统网络配置、不改 App 页面）。

## 1. 回归（门禁 `.build/test-all/20261221-181701-46957`，macOS App 2 项失败）
`AirTTYTerminalConnectionTests.testDaemonRestartAndReplacementRenderWithRetainedOutputAndDiscardNotice`（:265）与 `AirTTYNetdKillTests.testRealDaemonKillRecoversLocalAndDirectSSHTerminalsWhenRequested`：**连接服务重启期间用户打的字必须进入 Q40 排队**（`queuedInputBytes` 增加），恢复后按原语义送达或在会话被替换时 `.discarded` 一次。B1 的 `InputCursor.advance(.daemonRestarting)` 清空 sessionID / writable 后，`captureUserSubmissionStamp` 直接拒收，破坏了这一产品行为。

## 2. 结构整理（Claude 读代码发现的打补丁写法，与第 1 项同根）
「这次写入是否仍有效」现在散在四处、各带一套条件：`WriteAdmissionSnapshot.allows`（用可选 `replyEpoch` 在比较时临时覆盖）、`TerminalSessionInputGate.isValid`、`captureImmediateStamp`、`TerminalDelivery…deliveryRejection`；另有 `captureUserSubmissionStamp(localReservation:)` 布尔豁免、`TerminalSessionWriteQueue.swift:90` 对 `.key` 预留的 `continue` 跳过。要求：
- 引入**一个**准入种类（如 `unbound`〔启动前本地预留〕、`user`〔可经 Q40 跨断线排队〕、`reply`〔不跨断线〕、`delivery`〔不进 Q40〕），每次准入记录种类 + 印章；
- **唯一**判定函数（输入：准入 + 当前门状态；输出：有效 / 排队等待 / 拒绝原因），队列清理、写出、输入跟随、投递结算、按键预留全部只调用它；
- 删除 `localReservation` 参数、`replyEpoch` 条件覆盖、多余判定函数与 `.key` 跳过分支，`rg` 零命中证明；
- 第 1 项的「重启期间排队」由 `user` 种类在该函数中自然表达，不另加分支。

先在报告开头用 3–5 行说明你是否同意这个整理方向（不同意就给出更简单的统一方案并按你的方案做），再实施。每项先 RED 后 GREEN：第 1 项用上述两个 App 测试 + 一个 Core 层等价用例；第 2 项用现有 B1a/B1b 定向集合保持全绿。段末：SSHMonKit 定向 + TSan 一次，以及 `xcodebuild test -only-testing` 跑上述两个 App 测试。

省额度：只读相关片段；报告 1 页追加到 worktree `docs/refactor/phase-2-evidence/p2-02b2-B1b.md` 末尾「fix2」小节后停止。
