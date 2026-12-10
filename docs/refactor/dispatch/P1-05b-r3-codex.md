你是 Codex，执行 AirTTY 重构任务 P1-05 的 **5b-r3：清理 5b-r2 审查中发现的补丁写法与维护隐患**。

**执行方说明**：本步获准修改 `Packages/SSHMonKit/**`、`App/macOS/**`、`App/Tests/**`。不得修改 `mesh/**`、`Packages/SwiftTerm/**`、`App/iOS/**` 和 P1-00 契约文档。
工作区里有 5b-r2 未提交的改动（已经审查，主体通过），在它的基础上修改。不要 commit。产品尚无正式用户，旧写法直接删除。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-00-interface.md` §10 Q41、Q42、Q44、Q45、Q46
3. `docs/refactor/cards/P1-05.progress.md` 的「5b-r2（Codex）」与「5b-r2 审查（Claude）」两节

## 范围

### 1. netd 保活不再自造报错（`App/macOS/Mesh/MeshDaemonController.swift` 等）
现状：`startObservingDaemonLink` 以 `silent: true` 调用 ensure，失败后自己写一条通用横幅，手动设置 `status.running = false/true`，再通过比较横幅文本（`bannerMessage == unavailableMessage`）来清除横幅。
- 改为调用 `ensureDaemonRunningIfNeeded(silent: false)`，复用 ensure 已有的、带准确原因的报错。
- 删除观察任务中的 `unavailableMessage`、`setBanner(...)`、`status.running` 写入和文本比较。
- 横幅来源显式化：在控制器中增加 `bannerSource`（枚举，至少区分 `daemonLifecycle` 和其他来源）。`setBanner` 接收来源参数，ensure 路径的报错标记为 `daemonLifecycle`。新 epoch 的 `refreshAfterBootstrap` 成功后，只清除来源为 `daemonLifecycle` 的错误横幅。全项目不得再用比较横幅文本的方式做判断。
- `status` 只由 `applyStatus` 或刷新结果写入，观察任务不得直接修改。
- 测试：
  - ensure 失败时，横幅显示 ensure 给出的具体原因（用 `netdURLProvider` 指向不存在的路径）。
  - 新 epoch 恢复后，`daemonLifecycle` 横幅被清除。
  - 其他来源的错误横幅不受影响。
  - 同一 epoch 重复 `.up` 不触发刷新（已有，保留）。

### 2. 健康终端上的「重新连接」不得是空操作
现状：`canReconnectProvider` 在 `.connected` 时为真，`reconnect()` 调用 `service.reconnectNow`。按 Go `SessionLifecycle.ReconnectNow`，它对健康连接是空操作，违反「零假按钮」。
- 在 `SSHTerminalSession` 中定义一个计算属性（例如 `reconnectAction`），返回 `.reconnectNow`（`daemonRestarting`，或 SSHCore 重连中，即 `isAutoReconnecting`）、`.start`（`idle`、`ended`、`failed`）或 `nil`（其他情况，包括健康的 `.connected` 与首次 `.connecting`）。
- `canReconnectProvider`、Enter 键触发的 `reconnectRequested`、命令菜单、Workbench 菜单、浮层「立即重连」按钮，都改为依据这个属性判断是否可用和执行什么动作；`reconnect()` 只根据它分派，不再自己判断状态。
- 测试：健康 `.connected` 时属性为 `nil`，`reconnect()` 不调用服务；四种可用状态分别映射到正确的动作。

### 3. `AirTTYTerminalAttachment` 的结构改清楚（`SSHMonCore/Connection/AirTTYTerminalAttachment.swift`）
公开 API（Q46）不变，只重构内部：
- 删除外层 `withTaskGroup` 的 `notices` 以及穿过 `runRound` 和 `finish` 的 `inout TaskGroup<Void>`。改为每个句柄一个转发任务，`private var inputForwarder: Task<Void, Never>?`。替换句柄时显式 `await inputForwarder?.value`（前任的 `inputEvents` 在 relinquish 或 close 时结束，flushed 或 discarded 通知先于 `.attached` 送达）。`finish` 时同样等待。
- 把每一轮的链路观察收成一个文件内私有类型（例如 `LinkEdges`）：
  - 构造时订阅 `service.events.updates()`。
  - `next()` 返回下一个 `.down → .up` 边沿或 `reconnect` 请求。
  - `cancel()` 结束订阅。
  - `reconnectNow()` 在等待期间通过它投递请求。
- `run()` 读起来应是一个循环：订阅 → 打开 → 等结局 → 不是 `daemonUnavailable` 就结束，否则等边沿，再以旧句柄为前任重开。
- 被替换的旧句柄一律显式结束：有 `ptySessionID` 的已经 `detach()`；没有的显式调用 `close()`，不再依赖 `deinit`。
- 不得引入计数器、`Task.sleep`、轮询或一次性标志。`AirTTYTerminalAttachmentTests` 的 11 项保持通过且不放宽。另外补一项：替换无 `ptySessionID` 的旧句柄时，它的 `close()` 被调用。

### 4. 自动新开的 shell 必须有新的 `generation`（`TerminalConnectionDriver`）
现状：`generation` 只在 `open()` 和 `close()` 时更新。自动续接或新开的 shell 沿用旧值，所以旧 shell 发出的目录探测结果、`flushQueuedCommandIfNeeded` 等异步回调，可能被新 shell 采用。
- 驱动渲染每个 `.attached` 事件时都更新 `generation`。
- 测试：自动新开后，旧 `generation` 发起的 `currentDirectory` 结果不会被发布。

## 硬性要求
- Swift 文件不超过 500 行；Swift 6 严格并发；不新增依赖；不修改系统网络配置；不 commit；不修改 P1-00。
- 新增的等待一律由事件驱动。
- 扫描结果为零命中：`git grep -n "unavailableMessage\|bannerMessage ==\|notices: inout\|inout TaskGroup" -- App/macOS Packages`。

## 自查（写进结果）
1. 列出所有调用 `setBanner` 的位置及其来源。
2. 列出所有「重新连接」入口及其判断依据。
3. 用一段话描述重构后的 `run()`。
4. 还有没有补丁写法？

## 验收
在仓库根目录：
```sh
swift test --disable-sandbox --build-system native --package-path Packages/SSHMonKit --scratch-path .build/spm-sshmonkit
./scripts/check-apple-standards.sh && ./scripts/check-go-file-size.sh
./scripts/test-all.sh
```
- 已知可以不修：iOS 构建在 5d 之前失败；`check-unwired-hooks.sh` 报 iOS `NewSessionSheet.onConnected`。
- macOS App 测试必须全部通过。
- 再跑一次 `AirTTYNetdKillTests`，复现方法见 `docs/refactor/phase-1-evidence/p1-05b-r2-netd-kill.md`。
- 已知偶发失败：`SFTPUploadResumeTests.testZeroByteUpload…`、`AgentDiscoveryTests.testDetectAllRunsParallel…`。如果出现，单独复跑并记录。

## 交付
- 在 `docs/refactor/cards/P1-05.progress.md` 末尾追加「5b-r3（Codex）」一节，列出改动和删除的文件、符号。
- 日志写到 `docs/refactor/phase-1-evidence/p1-05b-r3-test.log`。
