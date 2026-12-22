# P2-06C-D 收尾小修（fix2）· agy

先完整读 `docs/refactor/cards/AGY-CODE-RULES.md`，全程遵守。工作区：`/Users/y/data/ios/sshmon-wt/p2-06c-d`，改动叠加在现有未提交 diff 上。不要运行 git，也不要读 `.git`。

**背景**：返工 1 的 4 项修复，Codex 复审确认 3 项通过。剩下 1 个 P1，另外 Claude 读代码时发现 3 处「只为测试保留的生产路径」。本卡只做下面 4 项，不做别的。

## 1. P1：未打开的存档删除失败后，重试会误报「已忘记」
- **现象**：存档能读到，但删除时失败（例如磁盘满）。`forgetUnopenedCheckpoint`（`TerminalStore+Recovery.swift:331` 起）创建的临时 `TerminalSessionCore` 随即被释放。用户点「删除失败 · 重试」后，`retryPendingRemoval` 会重新查询存档；`TerminalCheckpointCatalog.readGrant` 在 `pending[key] != nil` 时返回 nil，`reads` 直接 `continue`，于是查询结果是 `.notFound`，界面误报 `.forgotten`。文件其实还在，重启后历史又会出现。
- **方向（结构性）**：删除的唯一所有者是那个 Core，它本身就有 failedRemoval 重试的语义。删除失败时，Store 要按 sessionID 留住这个 Core；重试时调用同一个 Core 的 `forget(.historyOnly)`，不要重新查询存档。删除成功或账号撤权时释放它，撤权由 `revokeAllSessionsForLogout` 一并清理。
- **不要**：在 `loadCheckpointRead` 里给 pending 项开特例；改 `SSHMonCore` 的 catalog。
- **测试**：先 RED，再 GREEN。用注入的失败 IO 让第一次删除失败，接着点重试：在 IO 仍然失败时，结果必须是 `.removalFailed`；IO 恢复后重试，结果为 `.forgotten`，并且再读一次确认文件真的不在了。

## 2. `signAndPasteAIOpsFix` 的 `writeTarget` 改为必传
- 删掉 `= nil` 默认值，也删掉 `if let writeTarget … else` 中不带 target 的那个分支。测试改为传 `session.writeTarget`。
- `matchingConnectedSession` 和 `signAndPasteAIOpsFix` 里各写了一份「节点 ID / 非 subnet / 无 jumpChain」判断，收拢成一个谓词，两处都调用它。

## 3. 删除只剩测试在调用的 `TerminalSessionLifecycleRouter.performClose`
- 生产代码已经全部改走 `TerminalSessionConfirmationCoordinator.requestClose`。删掉 `performClose`，3 处测试改为调用 coordinator 的 `requestClose`，再通过 `TerminalLifecycleConfirmationModifier.confirm` 或 coordinator 的 `performConfirmation` 走完流程。
- `TerminalLifecycleConfirmationSpec: TerminalLifecycleConfirmationPresenting` 这条一致性声明，如果已经没有生产调用方，也一并删掉。

## 4. 删除 `MobileKeychainStore` 上只剩测试在调用的帮助方法
- 删掉 `readAuthBundleData` / `saveAuthBundleData` / `clearAuthBundle`。测试改为调用 `readData(account: MobileKeychainStore.defaultAuthSessionAccount)`。

## 验收
- iPhone 17 Pro 和 iPad Pro M4 的套件都必须 0 失败。
- 双轨 `./scripts/test-all.sh --track direct` 与 `--track mas`：
  - `macos-app` 里唯一的已知失败 `testB6_DemoModeStoreIsCompletelyIsolatedFromUserDefaultsStandard` 是主线上的旧缺陷，05C-D 已经修好。本卡不要动它，在报告里注明即可；
  - 其余步骤全部 PASS。
- 构建或门禁运行时间较长时，用 `sleep 60` 循环等待，不要提前退出。每次只执行一条简单命令（不要用管道、`&&` 或 `;`），输出写到 `.build/` 下的文件里。
- 在 `docs/refactor/phase-2-evidence/p2-06c-d.md` 末尾追加「收尾小修 fix2」一节，写明：改了哪些文件、删了哪些符号、RED/GREEN 记录、门禁 summary 路径。
