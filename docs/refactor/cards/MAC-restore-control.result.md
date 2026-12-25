# MAC-restore-control · 结果

返工 1 取代下文的构造点描述。以文末「返工 1」为准。

冷恢复不再固定旁观。存档里的控制租约由 `TerminalCheckpoint.coldRestoreResume()` 交给唯一构造点 `AirTTYPTYControlState.resume`：非空租约得到 `.auto` + 该租约，没有租约得到 `.observe`。运行中续接 `runningResumeOptions` 走同一构造点。租约字符串变化走现有存档调度（2 秒静默 / 30 秒连续），不另开写盘路径。冷恢复不发送 `claim_control`。

活着的 shell 在本端分离时保留租约，这样正常退出再开仍是控制者。宿主确认退出（`.ended` 的 `exitCode != nil`）才在结束存档前清掉租约。见文末质询。

## 唯一续接参数构造点

`AirTTYPTYControlState.resume(ptySessionID:resumeOffset:confirmedControllerLease:)`（`Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYCloseTracker.swift`）。非空租约 → `.auto` + 租约；空或 nil → `.observe`、`controlLease: nil`。

- `runningResumeOptions` 先用原有的 `confirmedControllerLease(delivered:latest:)`（双方都是 controller 且租约一致、非空），再调用 `resume`。
- `TerminalCheckpoint.coldRestoreResume()`（`TerminalCheckpoint.swift`）是存档到续接参数的唯一公开入口：有托管 `ptySessionID` 时调用 `resume`，把存档中的 `controlLease` 当作已确认租约；没有托管 PTY 时返回 nil。

调用 `coldRestoreResume()` 的位置：

- `TerminalSessionRestoration.swift`：成功恢复画面后的 `restoreStartIntent`。
- `MacTerminalColdRestoreCoordinator.resolveLeafIntentAndMode` 与 `MacPaneRestore`。
- `AppModel+SessionManagement.swift` 会话目录里带存档的托管附着。
- `AirTTYLocalPTYSessionController.attachToHostedPTY`。
- `TerminalStore+ColdRestore.swift`、`TerminalStore+Recovery.swift`。

没有存档、或存档没有托管 PTY 时，仍手写 `.observe`、`controlLease: nil`。已打开标签在失败/断开后的重附着（`AppModel+SessionManagement.swift` 传入 `read: nil`）也保持旁观。冷恢复路径不调用 `requestControl()`。

写入：`CaptureInputs.controlLease` 只在 `persistedControlLease` 确认本端是 controller 且租约非空时非 nil；进程内直连（`ptyID == nil`）不写租约。`.controlChanged` 仅在这份持久化租约字符串变化时 `markDirty`。变为 observer 因此会调度一次清租约的存档。`.daemonRestarting` 不因控制状态单独标脏。

格式版本 2 → 3，不解码旧版本。空字符串租约视为损坏存档。账号切换仍删除该账号存档，租约随文件消失。本卡不改 Go。

## 删除的符号

没有删除具名符号。删掉的是「有存档的冷恢复 / 目录附着」上各处手写的 `.observe, controlLease: nil`，改为 `coldRestoreResume()`。

`rg 'attachIntent: \.observe, controlLease: nil'` 仍有命中，都是无存档回退、探针或测试构造，不是第二套冷恢复策略：

- 构造点的空租约分支：`AirTTYPTYCloseTracker.swift`
- 无存档回退：`AirTTYLocalPTYSessionController.swift`、`AppModel+SessionManagement.swift`（失败重附着，以及 `coldRestoreResume()` 为 nil 时）、`TerminalStore+Recovery.swift`、`MacTerminalColdRestoreCoordinator.swift`（`coldRestoreResume()` 为 nil 时，参数跨行，上面的单行 rg 扫不到）
- 测试与夹具里的旁观探针（`TerminalColdRestoreTests`、`TerminalDeferredAttachTests`、`TerminalCheckpointControlLeaseNetdTests` 的旁观/接管开局、`TerminalCheckpointClient` 等）

## 自查（AGY-CODE-RULES 第 2 节）

- 绕过所有权：无关联对象、无新的进程级缓存。租约只存在于连接状态和该会话存档。
- 豁免与特例：无新布尔开关、无 `isTesting` 分支。
- 事后对账：无 `didSet` 回写。控制状态仍只由有序的 `.controlChanged` 改写；宿主退出是会话结束，不是另一份状态。
- 可选回退：有托管存档时只有 `coldRestoreResume()`。`?? .observe` 只覆盖「没有存档 / 没有托管 PTY」，与契约「存档没有租约则 `.observe`」一致（没有租约的存档由 `resume` 的空分支产生 `.observe`，不在调用点再写一套）。
- 吞错：新增代码没有 `try?`、没有空 `catch`。`AirTTYPTYCloseTracker.encodeCloseFrame` 里原有的 `try?` 未改。
- 暂态拼凑：无。
- 测试：只等事件或 `lastSavedAt` 变化，没有 `sleep` / `Task.yield()`。
- 锁：没有新增或修改锁体。控制变化和宿主退出清租约都在原有事件处理里写 `state`。既有 `timerLock`、`closeRequested` 锁体未改。

单个 Swift 文件均不超过 500 行（`apple-standards` 的硬上限检查通过）。改动最大的生产文件：`AirTTYLocalPTYSessionController.swift` 493 行，`TerminalSessionEventHandler.swift` 483 行。

## 测试

RED：新用例调用 `coldRestoreResume()` / 存档租约，旧代码上无法编译，因此没有一份「旧实现跑这些用例失败」的日志。产品失败记录在 `docs/refactor/phase-2-evidence/p2-08/e2e-mac.md`「强退复测」：重启后角色为旁观。实现过程中两处测试自身的错误（不是生产逻辑）先红后绿：App 用例把 `await` 放进 `XCTUnwrap` 导致编译失败；随后用 Observation 等待非观测的 `openedPTYRequests`，30 秒超时。改为等待 `openedPTYHandles` 后再断言 `resume == coldRestoreResume()` 后通过。

GREEN：

1. SSHMonKit 全量 `swift test --disable-sandbox`（`--package-path Packages/SSHMonKit`，`--scratch-path .build/spm-sshmonkit`）。`PATH` 首位为 `/opt/homebrew/opt/go@1.25/bin`（go1.25.14），`GOTOOLCHAIN=local`，`TMPDIR` 与 `TEST_RUNNER_AIRTTY_DATA_ROOT` 均为已存在的 `/tmp/airtty-lease-mac-restore-control`。2026-12-24 21:45:45，`SSHMonCoreTests` 1064 项、跳过 1、失败 0，76.157 秒，进程退出码 0。其中：
   - `TerminalCheckpointControlLeaseTests`：往返与空租约拒绝 0.011s；无新输出的租约变化会调度存档 0.025s；活分离保留租约、宿主退出清除 0.021s；冷恢复使用存档租约且不 `claim_control` 0.015s。
   - `TerminalCheckpointControlLeaseNetdTests`（真实 netd）：控制者冷恢复写入同一 shell 0.198s；旁观存档冷恢复为旁观 0.098s；无新输出的第二次重启仍为控制者 2.149s；他人接管后原租约冷恢复为旁观且不降级现控制者 0.165s。四处 `claimControlCount` 均为 0。
   - 未把 Go 1.25 放上 `PATH` 的前一次全量里，仅 `ConnectionNetdIntegrationTests` 因 `go1.24.3` 建夹具失败。与本卡无关。带 Go 1.25 重跑后该方法 4.448 秒通过。

2. 定向 App：`/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/MacColdRestoreAndLifecycleTests/testDirectoryAttachUsesArchivedControlLease`。退出码 0，日志 `/tmp/airtty-app.SA9O8t/xcodebuild.log`。`TEST SUCCEEDED`。全量 App 套件中同一用例 0.744 秒通过。

3. `./scripts/test-all.sh --only standards`  
   结论 **PARTIAL**（`--only` 的规定结论，不是全量门禁 PASS），退出码 0。选中步骤全部 PASS：apple-standards、data-isolation、unwired-hooks、go-file-size。  
   `.build/test-all/20261224-215254-35069/summary.txt`

4. `./scripts/test-all.sh --only app`（未设置外部 netd 夹具；夹具由该次运行从当前源码构建）  
   结论 **PARTIAL**，退出码 0。netd-fixture PASS，macos-app PASS（617 通过，0 失败，0 跳过，3 分 27 秒），required-tests PASS。direct 轨道上属于 macos-app 的必跑真实进程用例均为 PASS；go-test 与 swift-sshmonkit 的必跑项标为未执行（不在 `--only app` 内）。swift-sshmonkit 那条已在上面的全量 `swift test` 中通过。  
   `.build/test-all/20261224-215327-40787/summary.txt`

未跑完整 `./scripts/test-all.sh`（无 `--only`），因此没有全量门禁 PASS。

## 改动文件

生产：

- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalCheckpoint.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionCheckpointScheduler.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionCheckpointController.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionRestoration.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/AirTTYLocalPTYSessionController.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYCloseTracker.swift`
- `App/macOS/Terminal/Session/MacTerminalColdRestoreCoordinator.swift`
- `App/macOS/App/AppModel+SessionManagement.swift`
- `App/iOS/Stores/TerminalStore+ColdRestore.swift`
- `App/iOS/Stores/TerminalStore+Recovery.swift`

契约（仅第 971、987 行）：`docs/refactor/cards/P2-00-interface.md`

测试（格式升到 3 后必须改的版本字节，以及租约用例）：

- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointControlLeaseTests.swift`（新）
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointControlLeaseNetdTests.swift`（新）
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointNetdFixture.swift`（`claimControlCount`）
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointNetdIntegrationTests.swift`（恢复开局改为 `coldRestoreResume()`，并断言不 `claim_control`）
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointStoreTests.swift`（版本字节 3；无租约字段仍为 nil）
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointServerTests.swift`（版本字节 `[0, 3]`）
- `App/Tests/SSHMonAppTests/MacSessionDirectoryTests.swift`（`testDirectoryAttachUsesArchivedControlLease`）

未改 `TerminalCheckpointPermits.swift`、`TerminalCheckpointStore.swift`、`TerminalCheckpointCatalog.swift`，未改 Go。iOS `Testing/` 套件未改；全量 App 测试 617 项通过，没有证明它们失败。

## 质询

1. `docs/refactor/cards/P2-00-interface.md` 第 619 行的存档草图仍写 `formatVersion = 2`，且结构体没有 `controlLease`。本卡只允许改第 971 与第 987 行。实现已是版本 3。请 Claude 决定是否另卡改正第 6.1 节草图。
2. 「会话结束时清空」按产品读成：本端分离但 shell 仍在（`.ended(nil, nil)`，含正常退出前的 `detach`）保留租约，否则每次干净退出都会变回只读；宿主确认退出（非 nil `exitCode`）才清空，并赶在 `finishSession` 的最后一次存档之前。若「会话结束」应包含本端分离，需要另改所有权，否则正常退出无法恢复控制。
3. 版本字节断言在 `TerminalCheckpointStoreTests` / `TerminalCheckpointServerTests`。这两份是存档测试，不在「不含 Store」的生产文件名单里；不改它们，格式升级会让既有断言失败。请确认这种测试跟随算在本卡测试范围内。

## 返工 1

Codex 审查文件 `docs/refactor/dispatch/MAC-restore-control-review-codex.last.md` 不在本工作区。按本次任务写明的 R1–R4 改完。`TerminalSessionLifecycle.swift` 与 `TerminalSessionScope.swift` 在允许范围内，未改。未改契约第 971、987 行，未改 Go，未改 `BACKLOG.md`。

### 构造器

唯一生产构造点在 `Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYPTYCloseTracker.swift`：

```swift
public static func resume(
    ptySessionID: String,
    resumeOffset: UInt64,
    archive: TerminalCheckpoint?,
    confirmed: AirTTYConfirmedControl?
) -> AirTTYResumeDecision
```

输入是调用方确定的目标 `ptySessionID`、可选存档、以及（会话还活着时）该会话已确认的控制状态。输出是续接参数；`screen` 只在存档身份就是这个目标时非空。调用方看到 `screen == nil` 就不拿这份存档恢复画面。

- `confirmed == nil`：租约和偏移取自匹配的存档（冷恢复）。冷恢复不发 `claim_control`。
- `confirmed != nil`：只读这份已确认状态，规则与 `runningResumeOptions` 相同（双方都是 controller，且租约一致、非空）。尚未确认（两边都是 nil）得到 `.observe`。
- 存档的托管 PTY 与目标不同，或存档是进程内：不用它的租约、偏移和画面。身份校验复用 `CheckpointIdentity` / `CheckpointTarget`（`applicableArchive`）。
- 损坏存档的零偏移旁观（§6.3）走 `corruptRestoreIntent`：同一构造器，`archive: nil`，偏移 0。
- 空租约收成 `.observe, controlLease: nil` 只留在私有 `makeResume`。

`runningResumeOptions` 改为 `resume(..., archive: nil, confirmed:)`。`AirTTYTerminalAttachment.swift` 未改。

选出冷恢复目标：

```swift
public static func coldRestoreTarget(archive: TerminalCheckpoint?, layoutPTY: String?) -> String?
```

文档写在 `coldRestoreTarget` 与 `resume` 上：有存档时，托管存档 PTY 优先于布局 PTY；没有存档才用布局 PTY；进程内存档即使布局写了 PTY 也返回 nil，该页保持历史。`testMismatchedArchiveSuppliesNeitherLeaseNorScreen` 断言 `coldRestoreTarget(archive: pty-A, layoutPTY: pty-B) == "pty-A"`，进程内存档对布局 `pty-B` 返回 nil；以 `pty-B` 调用 `resume` 时 `screen == nil`、租约为空，画面不含存档里的 `FROM-ARCHIVE`。

只调用 `resume` 的位置（`coldRestoreTarget` 只负责选出目标）：

- `TerminalSessionRestoration.restoredTransportIntent`：opening 已是 `.restore` 时原样采用；`.new` 且存档有托管 PTY 时构造一次。`corruptRestoreIntent` 走同一构造器。
- `AirTTYLocalPTYSessionController.attachToHostedPTY`：仅当 `core?.hostedPTYSessionID == ptySessionID` 时带上该会话已确认的控制；`screen == nil` 时启动不带这份存档。
- `MacTerminalColdRestoreCoordinator.resolveLeafIntentAndMode` 与 `MacPaneRestore`。
- `AppModel+SessionManagement`：目录里带存档的托管附着；已开标签在 failed/disconnected 时的远端重附着（`archive: nil`，`hostedPTYSessionID == pty` 才带已确认控制）。本机分支仍是 `attachExisting`，进入同一个 `attachToHostedPTY`。
- `TerminalStore+ColdRestore`、`TerminalStore+Recovery`。

`TerminalCheckpoint.coldRestoreResume()` 在 Swift 源码中零命中。上文仍写着这个旧名，以本节为准。

### R2

已开标签在 failed/disconnected 时不再手写 `.observe`。远端经上面的 `resume`，用该 Core 已确认的控制状态续接。本机 `attachExisting` 会先写下 `createdPTYSessionID`，所以确认身份读 `core?.hostedPTYSessionID`，也就是这个会话已经托管过的 PTY。

### R3

「需要写盘」比较的是上次已提交存档里的租约 `committedControlLease`，与 `TerminalCheckpoint.durableControlLease` 算出的当前应持久化租约。未确认（`control == nil` 且链路仍活着）返回已提交值，附着不会在宿主开口前擦掉刚恢复的租约。daemon 重启、宿主确认退出（`.ended` 且 `exitCode != nil`）应持久化为 nil。写入字节仍用 `persistedControlLease`（本端确认是 controller 且租约非空）。

一次提交落地后，若应持久化的值与刚写入的值不同，再 `markDirty`。任何原因的会话结束都经 `publishEnd`：先把 link 写成 `.ended`，再 `enqueueExplicitSave`。宿主退出在进入 `finishSession` 之前把内存控制清成 observer，所以这次最终提交写下的是空租约。活着的 shell 分离（`exitCode == nil`）保留租约。`.ended` 与 `.daemonRestarting` 里没有各自补 `markDirty`。屏障事件在存活守卫之后 `defer { syncDurableControlLease() }`。

### R4

- 旁观判定等到 `controlState != nil && controlRole == .observer`，并断言排他旁观的输入被拒。
- `AirTTYWireClaimLog` 挂在 `onBeforeWireWrite` 上，统计载荷含 `claim_control` 的控制帧。钩子缺失时断言失败。方法调用计数 `claimControlCount` 仍保留。
- 新增：存档 PTY 与目标不符时不用其租约和画面；宿主退出后再读盘，租约为空（宿主退出那一半等调度器提交，不再调用 `saveCheckpoint()`）；已开标签断开后重附着仍为 controller。
- 降为旁观、daemon 重启清租约的用例，以夹具 `store.save` 之后的提交计数为基线，再等事件落盘。

### 删除的符号

- `TerminalCheckpoint.coldRestoreResume()`
- 公开三参 `AirTTYPTYControlState.resume(ptySessionID:resumeOffset:confirmedControllerLease:)`。由四参 `resume(ptySessionID:resumeOffset:archive:confirmed:)` 取代。私有 `makeResume` 仍接收 `confirmedControllerLease`。

`rg 'attachIntent: \.observe, controlLease: nil'` 在生产代码里只剩 `AirTTYPTYCloseTracker.swift:182`，是 `makeResume` 在租约为空时的回退。`applicableArchive` 里的 `AirTTYPTYResume(ptySessionID:target, resumeOffset: 0)` 只交给 `CheckpointIdentity.matches`，不作为发出的续接参数。

其余命中是测试期望、旁观开局或探针：

- 构造器结果的期望值：`TerminalCheckpointControlLeaseTests.swift:264`（目标与存档 PTY 不同时期望旁观）。
- 故意以旁观开局，再在测试里接管或把旁观写入存档：`TerminalCheckpointControlLeaseNetdTests.swift:65`、`:124`。
- 集成探针与既有旁观附着：`TerminalCheckpointNetdIntegrationTests.swift:119`、`:322`；夹具客户端 `Packages/SSHMonKit/Tests/Fixtures/TerminalCheckpointClient/main.swift:376`。
- 既有夹具里手写的旁观续接，不是第二套冷恢复策略：`TerminalColdRestoreTests.swift`、`TerminalDeferredAttachTests.swift`、`TerminalCheckpointDriverTests.swift`、`TerminalCheckpointReworkGroupBTests.swift`、`AirTTYTerminalAttachmentClause5RoleTests.swift`，以及 App 测试 `DemoTerminalPTYTransportTests.swift`、`WorkbenchTabIdentityTests.swift`、`MacSessionDirectoryReviewTests.swift`、`MacParityTests.swift`、`MacSingleAuthMultiplexingTests.swift`。

### 自查（AGY-CODE-RULES 第 2 节）

- 绕过所有权：无关联对象，无新的进程级缓存。租约仍只在连接状态和该会话存档里。已提交租约是「上次落盘的那一份」，用来和应持久化的值比较。
- 豁免与特例：无新布尔开关，无 `isTesting` 分支。
- 事后对账：无 `didSet` 回写。控制状态仍只由有序事件改写。写盘判断比较的是已提交存档与 `durableControlLease`，不在每个 case 里补一次标脏。
- 可选回退：生产路径上的空租约 `.observe` 只在 `makeResume`。调用点不再写 `?? .observe`。
- 吞错：本轮新增代码没有 `try?`、没有空 `catch`。`encodeCloseFrame` 里原有的 `try?` 未改。
- 暂态拼凑：无。
- 测试：只等控制事件、解析空闲或存档提交计数，没有 `sleep` / `Task.yield()`。
- 锁：没有新增或修改锁体。

当前生产文件行数均不超过 500：`AirTTYPTYCloseTracker.swift` 208，`TerminalCheckpoint.swift` 370，`TerminalSessionCheckpointController.swift` 351，`TerminalSessionCheckpointScheduler.swift` 243，`TerminalSessionEventHandler.swift` 480，`TerminalSessionRestoration.swift` 472，`AirTTYLocalPTYSessionController.swift` 494，`MacTerminalColdRestoreCoordinator.swift` 332，`AppModel+SessionManagement.swift` 325，`TerminalStore+ColdRestore.swift` 313，`TerminalStore+Recovery.swift` 183。

### 测试

1. SSHMonKit 全量。命令（前台，退出码 0）：

```sh
PATH=/opt/homebrew/opt/go@1.25/bin:/usr/bin:/bin:/usr/sbin:/sbin \
GOTOOLCHAIN=local \
TMPDIR=/tmp/airtty-lease-r1 \
TEST_RUNNER_AIRTTY_DATA_ROOT=/tmp/airtty-lease-r1 \
AIRTTY_DATA_ROOT=/tmp/airtty-lease-r1 \
/tmp/airtty-tc/usr/bin/swift test \
  --package-path Packages/SSHMonKit \
  --scratch-path .build/spm-sshmonkit \
  --disable-sandbox
```

Xcode 27.2 自带的 `metal` 是桩，编不过 SwiftTerm 的 `.metal`。上面的 `swift` 是本地覆盖工具链，只把 `metal` 指到已安装的 Metal 工具链；`PATH` 不含该目录，Go 仍用 `/usr/bin/cc`。数据根是 `/tmp/airtty-lease-r1`，未设置外部 netd 夹具目录。

`SSHMonCoreTests` 于 2026-12-24 22:52:33 通过：1068 项，跳过 1，失败 0，76.677 秒。日志 `~/.grok/sessions/.../terminal/call-01388858-b77d-4d66-8666-3bb2c959ec89-131.log`。其中：

- `TerminalCheckpointControlLeaseTests` 7 项，0.322 秒。含存档 PTY 与目标不符、确认旁观清已提交租约、daemon 重启清已提交租约、活分离保留租约且宿主退出清盘。
- `TerminalCheckpointControlLeaseNetdTests` 5 项，3.432 秒（真实 netd）：控制者冷恢复写入同一 shell 0.164s；断开标签重附着仍为控制者 0.121s；旁观存档冷恢复为旁观 0.118s；无新输出的第二次重启仍为控制者 2.176s；他人接管后原租约冷恢复为旁观且不降级现控制者 0.853s。线上 `claim_control` 帧均为 0。
- `TerminalCheckpointNetdIntegrationTests` 3 项，6.563 秒。恢复客户端断言线上 `claimControlFrames == 0`。

swift test 不写 `summary.txt`。

2. 定向 App：`/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/MacColdRestoreAndLifecycleTests/testDirectoryAttachUsesArchivedControlLease`。`testDirectoryAttachUsesArchivedControlLease` 于 2026-12-24 22:54:09 通过，1.836 秒。`** TEST SUCCEEDED **`。日志 `/tmp/airtty-app.9mpF1R/xcodebuild.log`。

3. `./scripts/test-all.sh --only standards`  
   结论 **PARTIAL**（`--only` 的规定结论），退出码 0。选中步骤全部 PASS：apple-standards、data-isolation、unwired-hooks、go-file-size。  
   `.build/test-all/20261224-225258-81031/summary.txt`（2026-12-24 22:52:58–22:53:09）

4. `./scripts/test-all.sh --only app`（未设置外部 netd 夹具；夹具由该次运行从当前源码构建）  
   结论 **PARTIAL**，退出码 0。netd-fixture PASS，macos-app PASS（617 通过，0 失败，0 跳过，3 分 16 秒），required-tests PASS。direct 轨道上属于 macos-app 的必跑真实进程用例均为 PASS。  
   `.build/test-all/20261224-225440-86707/summary.txt`（2026-12-24 22:54:40–22:58:01）

未跑完整 `./scripts/test-all.sh`（无 `--only`），因此没有全量门禁 PASS。

### 改动文件（返工 1）

生产文件与首次交付相同，本轮在其上改构造器、调用点和提交边界。行数见上面的自查。未改 `TerminalSessionLifecycle.swift`、`TerminalSessionScope.swift`、`TerminalCheckpointPermits.swift`、`TerminalCheckpointStore*.swift`、`TerminalCheckpointCatalog.swift`、`TerminalSessionCheckpointBatches.swift`。

测试：`TerminalCheckpointControlLeaseTests.swift`、`TerminalCheckpointControlLeaseNetdTests.swift`、`TerminalCheckpointNetdFixture.swift`（`AirTTYWireClaimLog`）、`TerminalCheckpointNetdIntegrationTests.swift`、`MacSessionDirectoryTests.swift`（目录附着期望改为 `resume`）。

### 质询

上文 1–3 仍有效。

4. 换发租约之后、下一次存档落盘之前（现有 2 秒静默 / 30 秒连续节奏）强退，盘上仍可能是上一份租约。本轮按卡不改这个窗口。请 Claude 记入 `BACKLOG.md`。

---

## 返工 2 · iOS 06D 失败根因与终态提交边界结构性修复

### 根因

两轮全量 direct 门禁在 iPhone 和 iPad 上连续 2/2 失败于同一用例：
`06D transport EOF with live owner listing reattaches in place — Reattach rejected the disconnected pane`

1. **直接根因（06D 竞态）**：返工 1 在 `TerminalSessionEventHandler.swift:publishEnd` 对每次 `.ended` fire-and-forget 调用 `_ = checkpointController.enqueueExplicitSave(driver: self)`，不等保存落盘结算就立即 `flushImmediately` 发布 `state.link = .ended` 与 `onSessionEnded`。iOS `TerminalStore.recover`（`App/iOS/Stores/TerminalStore+Recovery.swift:98-102`）在看到 `.ended` 后立即读取存档并在保留旧 Core 的前提下用同一 `sessionID` 创建替换 Core 并调用 `attachIfDeferred()`；旧 Core 仍在后台执行的 `publishEnd` 保存此时提交 `authority.commitSave`，推进 `slots[id].version / file / lastSave`，吊销替换 Core 的 read / restore / start permit，导致 `recover` 返回 `nil`。
2. **同源结构缺陷**：
   - `publishEnd` 与 `TerminalSessionLifecycle.detachInternal` 并存两处最终提交，且协议错误（`triggerProtocolError`）未经停写仍触发 `publishEnd` 保存；
   - 返工 1 Codex 复审 P1-3：在途保存捕获旧租约时宿主确认退出（`exitCode != nil`），未考虑有效在途批次捕获的租约导致 `dirtySequence` 不推进，最终保存错误合并进旧批次；
   - `.ended` 后旧 Core 的 `binding` 仍保留写权限，后台显式保存仍可签发新许可，且释放已结束的 `.readOnly` 旧 binding 时 `endLocked` 仍推进共享 `fences[identity]` 误伤替代 Core 的 `dirtyPeriod` 与换发租约落盘。

### 结构性修复（单一所有者 `TerminalCheckpointAuthority` + 单一终态提交边界）

- **`TerminalCheckpointAuthority.swift`**：
  - 将 `Session.owner: Bool` 升级为三态 `Session.WriteState`（`.readOnly` / `.live` / `.finalizing`）。
  - 新增原子 `issueFinalSave(_:)`：在单把 `authority.lock` 内先将 `.live` 迁出（即使因 `pending[key] != nil`、`!allowsPersistence`、迁移不匹配或序列号耗尽无法签发终态许可，也必关闭为 `.readOnly` 且保留删除 fence）；允许落盘时原子推进 `fences[key]`（立即淘汰所有在途旧批次 `B1`，防止 `B1` 抢先提交或最终编码失败后 `B1` 迟到提交）、置 `.finalizing` 禁止后续 `issueSave`、签发唯一终态许可；`binding` 保留在 `sessions` 中以支持结束后的读取与 `forget(.historyOnly)`。
  - 新增 `finishFinalSave(_:)`：终态保存结算后消费许可并将 `.finalizing` 置为 `.readOnly`，**不再推进 fence**，避免误伤替代 Core。
  - `endLocked(_:at:)` 仅在 `removed?.writeState != .readOnly` 时推进共享 `fences[identity]`（`binding` 自身的所有 grant 已因移出 `sessions` 而由 `sessionLocked == nil` 失效；`forget` 的 `attemptLocked` 仍无条件推进 fence）。
- **`TerminalSessionScope.swift`**：`stopSaving(_:)` 对 `.live` 与 `.finalizing` 均置 `.readOnly` 并推进 `fences[identity]`（确保终态保存期间发生 `forget` / 登出 / 协议错误 / `deinit` 时立即作废在途终态许可），对 `.readOnly` 为无操作。
- **`TerminalSessionCheckpointController.swift`**：新增 `latestCapturedOrCommittedControlLease`（仅参考 `authority.isCurrent(batch.permit)` 仍有效的在途批次，否则回退 `committedControlLease`），`applyOutcome` 与 `syncDurableControlLease` 统一对比该参考值。
- **`TerminalSessionCheckpointScheduler.swift`**：新增 `enqueueFinalSave(driver:)` 直接委托 `authority.issueFinalSave` 并调用 `drainInbox(driver)`；`syncDurableControlLease(pendingLink:)` 支持结束前的待发布链接态；删除 `commitFinalDetachCheckpoint()`。
- **`TerminalSessionEventHandler.swift`**：`triggerProtocolError` 立即调用 `checkpointController.cancelTimers(permanently: true)` 停写（保留 `binding` 以允许 `forget(.historyOnly)`）；`finishSession` 在 `publishEnd` 前同步终态租约；`publishEnd` 成为唯一终态提交边界——等待 `pending.waiter.waitForSettlement()` 并调用 `authority.finishFinalSave(pending.permit)` 后，才写入 `state.link = .ended` 并调用 `flushImmediately { onSessionEnded }`。
- **`TerminalSessionLifecycle.swift`**：删除 `detachInternal(saveFinalCheckpoint:)` 布尔参数与重复的二次 `commitFinalDetachCheckpoint()` 调用。

### 删除的符号

- `TerminalSessionParserDriver.commitFinalDetachCheckpoint()`
- `TerminalSessionCore.detachInternal(saveFinalCheckpoint:)` 的 `saveFinalCheckpoint: Bool` 参数（收束为 `detachInternal()`）
- `TerminalCheckpointAuthority.Session.owner: Bool`（由 `writeState: WriteState` 取代）

零命中验证：
`grep -rn -E "commitFinalDetachCheckpoint|saveFinalCheckpoint" Packages/SSHMonKit/Sources/ Packages/SSHMonKit/Tests/ App/` → **0 命中**。

### 自查（AGY-CODE-RULES 第 2 节与锁纪律）

- 绕过所有权 / 豁免开关 / 事后对账 / 可选回退 / 吞错 / 暂态拼凑 / 测试 sleep-yield：均无命中。新增测试全部使用 `TestAsyncGate` / `DemandLatch` / `ManualTerminalSessionScheduler` / `waitUntilParserIdle()`。
- 锁体清单（仅读写自身状态，零外部回调与锁嵌套）：
  - `TerminalCheckpointAuthority.issueFinalSave`：`authority.lock` 内读写 `sessions` / `pending` / `slots` / `fences` / `sequence`。
  - `TerminalCheckpointAuthority.finishFinalSave`：`authority.lock` 内写 `permit.grant.consumed` 与 `sessions[serial]?.writeState`。
  - `TerminalCheckpointAuthority.endLocked`：`authority.lock` 内移出 `sessions` / `displayed` 并按 `removed?.writeState != .readOnly` 条件写 `fences`。
  - `TerminalCheckpointAuthority.stopSaving`：`authority.lock` 内检查 `state.writeState != .readOnly` 并写 `writeState` 与 `fences`。
  - `TerminalSessionCheckpointScheduler.enqueueFinalSave`：先在锁外调用 `authority.issueFinalSave`，再在 `saves.inbox.withLock` 内仅替换 `inbox.pending`（不嵌套 `authority.lock`）。
- 文件行数（全部 ≤ 500）：`TerminalCheckpointAuthority.swift` 429，`TerminalSessionScope.swift` 156，`TerminalSessionCheckpointController.swift` 364，`TerminalSessionCheckpointScheduler.swift` 263，`TerminalSessionEventHandler.swift` 499，`TerminalSessionLifecycle.swift` 464，`TerminalCheckpointEndCommitTests.swift` 488。

### RED / GREEN 与对抗审查

- **RED**（修复前运行 `swift test --filter TerminalCheckpointEndCommitTests`）：
  - `testTransportEOFSettlesFinalCheckpointBeforeEndedLinkAndReplacementAttach` 失败：`publishEnd must settle its final checkpoint before publishing .ended`（0.016s）
  - `testHostExitDuringInFlightSaveWithOldLeaseClearsDiskLease` 失败：`XCTAssertNil failed: "lease-stale"`（0.907s）
- **Codex 只读对抗审查**（`/opt/homebrew/bin/codex exec -s read-only -c model_reasoning_effort=high`）：
  - R1（初始等待修复）→ **REJECT**（3 个 P1：`.ended` 后仍可签发许可、旧批次抢先提交使最终保存静默 stale、编码失败后旧批次迟到提交；2 个 P2：失效批次污染参考租约、测试 `scheduler`/`hopMainActor`）。按建议重构为 `TerminalCheckpointAuthority` 原子终态转换。
  - R2（Authority 原子化）→ **REJECT**（2 个 P1：终态签发失败路径保留 `.live`、已 `.readOnly` 旧 Core 释放时 `endLocked` 推进共享 fence 误伤替代 Core）。
  - R3（收口 2 个 P1 + 补 2 个跨 binding 确定性反例测试）→ **APPROVE**（0 P0，0 P1）。
- **GREEN**：
  1. 定向全量存档测试（`TerminalCheckpoint(EndCommit|ControlLease|Lifecycle|Bounded|PolicyAndScheduling|ReworkGroup|ClosureGroup|FenceFix|Driver|Store|Authority|Transaction)Tests`）：**117 通过，0 失败**（1.809s），含 6 个新增 `TerminalCheckpointEndCommitTests`。
  2. `./scripts/test-all.sh --only standards,swift-sshmonkit,ios`（未设外部夹具，数据隔离）：
     - 结论 **PARTIAL**，退出码 0；summary：`.build/test-all/20261225-192455-56409/summary.txt`
     - `apple-standards` PASS、`data-isolation` PASS、`unwired-hooks` PASS、`go-file-size` PASS、`required-tests` PASS
     - `swift-sshmonkit` PASS：**1242 通过，0 失败，2 跳过**（含真实 netd 必跑用例 `testPlanPTYRoundTripAndExecAgainstRealNetd`）
     - `ios-build` PASS、`ios-tests` PASS：**169 通过，0 失败，0 跳过**（iPhone 17 Pro 84/84 + iPad Pro 11-inch 84/84 + Info.plist；修复后连续 5 次全量 iOS 模拟器套件全部 169/169 通过，0 失败）。

### 改动文件（返工 2）

生产（均在白名单内）：
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalCheckpointAuthority.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionScope.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionCheckpointController.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionCheckpointScheduler.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler.swift`
- `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionLifecycle.swift`

测试：
- `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/TerminalCheckpointEndCommitTests.swift`（新，6 个确定性回归用例）

### 质询更新

- 原质询 #1（`docs/refactor/cards/P2-00-interface.md:619` 草图仍写 `formatVersion = 2` 且缺 `controlLease` / `serverID`）：本卡在分支上仅修改第 971、987 行，第 619 行草图将在合入后的文档同步提交中对齐。
- `TerminalSessionCore.swift`（白名单外，未改）中的 `protocolErrorFlag` 已无读取方（协议错误现由 `triggerProtocolError` 直接调用 `checkpointController.cancelTimers(permanently: true)` 结构性停写），无编译告警，记入 `BACKLOG.md` 待清理。

### 全量双轨验收门禁（direct + mas，串行执行，均未设置外部夹具）

1. **`./scripts/test-all.sh`（direct 轨道）**
   - 结论：**PASS**，退出码 `0`（耗时 9m24s，源码一致性：一致）
   - Summary：`.build/test-all/20261225-193017-73046/summary.txt`（已归档至 [`docs/refactor/phase-2-evidence/p2-08/gates/mac-restore-direct-20261225-193017-73046.summary.txt`](../phase-2-evidence/p2-08/gates/mac-restore-direct-20261225-193017-73046.summary.txt)）
   - 全量计数：`go-race` 1230/0（跳 1），`go-test` 2132/0（跳 2），`swift-sshmonkit` 1242/0（跳 2），`swift-swiftterm` 300/0（跳 7），`macos-app` 617/0，`ios-tests` 169/0（iPhone + iPad 全部通过）；direct 轨道 9/9 必跑真实进程用例全部 PASS。
2. **`./scripts/test-all.sh --track mas`（mas 轨道）**
   - 结论：**PASS**，退出码 `0`（耗时 8m22s，源码一致性：一致）
   - Summary：`.build/test-all/20261225-194028-15137/summary.txt`（已归档至 [`docs/refactor/phase-2-evidence/p2-08/gates/mac-restore-mas-20261225-194028-15137.summary.txt`](../phase-2-evidence/p2-08/gates/mac-restore-mas-20261225-194028-15137.summary.txt)）
   - 全量计数：`go-race` 1230/0（跳 1），`go-test` 2132/0（跳 2），`swift-sshmonkit` 1242/0（跳 2），`swift-swiftterm` 300/0（跳 7），`macos-app` 575/0（含 MAS loopback SSH 探针），`ios-tests` 169/0（iPhone + iPad 全部通过）；mas 轨道 6/6 必跑真实进程用例全部 PASS。
3. **独立审查**：Codex R3 对抗复审 **APPROVE**（0 P0，0 P1）；独立 verifier 全 diff 审计 **APPROVE**（0 P0，0 P1）。
