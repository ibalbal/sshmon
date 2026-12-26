# NETD-notice-visibility 交付报告

- **任务来源**：Swarm Board `#75`（静默登录 / `NetdNoticeCallout` 不可见缺陷，源自 `HandsOnSignedD` `#72` 与 `docs/refactor/BACKLOG.md` `NETD-single-instance` / `P2-08c`）+ `#77`（LaunchAgent `SMAppService.status == .enabled` 但 `launchctl kickstart` 退出码 `113` 死循环恢复缺陷，源自 `#76`）
- **分支 / 基线**：`swarm-netd-notice-fix-cb332163`（基于 `refactor/p1-03` `5f6962a83684b5291e85c2640d673dd02b9669a1`）
- **Codex 只读对抗审查结论**：Round 7 主体 **`APPROVE — P0: 0 | P1: 0 | P2: 0`**；增量测试夹具修复 Round 9 **`APPROVE — P0: 0 | P1: 0 | P2: 0`**；P2-07 Retina 快照修复 Round 10 **`APPROVE — P0: 0 | P1: 0 | P2: 0`**（均锁定 `gpt-6.3-astra`，`model_reasoning_effort=high`，`-s read-only`；各轮审查结论见 `docs/refactor/dispatch/NETD-notice-visibility-review{1..10}-codex.last.md`）
- **独立反补丁复审**：`@verifier-notice` **`APPROVE — P0: 0 | P1: 0 | Anti-patch Rule #8: PASS`**（Board `#80`）
- **双轨全量验收门禁**：**Direct PASS（exit 0）+ MAS PASS（exit 0）**（`HEAD cfc7cd06`，源码一致性均为「一致」，零失败用例）
- **Apple HIG 5 维度审计**：**Good — Critical: 0 | High: 0**

---

## 0. 结构性方案说明（为什么更简单、更统一）

相比在登录弹窗或 Workbench 里零散补判错误字符串，本次采用单所有者结构性重构：

1. **正交反馈模型，彻底删除旧合并横幅 API**：
   - 将原先混装普通业务操作提示与 netd 生命周期/传输故障的 `BannerSource` / `bannerMessage` / `bannerIsError` / `bannerSource` / `setBanner` / `clearBanner` 彻底删除，拆分为相互独立的 `operationBanner`（普通操作结果）与 `daemonLifecycleFeedback: NetdLifecycleFeedback?`（netd 启动失败、传输错误、重复 bundle 指引、确认拒绝）。普通操作提示不再覆盖或误清 netd 故障。
2. **统一语义诊断与实时本地化**：
   - 新增 `NetdDiagnosticDetail`（值类型、无预翻译字符串缓存）和 `NetdLifecycleFeedback.Content`，以及 `NetdNotice` / `NetdRestartConfirmationTarget`，所有文案与弹窗语义在展示时经 `L10n` 实时求值（热切换中英文后已保留的通知、诊断与确认框立即全部翻译，无残留旧语言）。
   - `DaemonLaunchAgentController` 同步移除冗余 `lastError: String?` 与布尔包装 `start()` / `restart()`，统一使用 `lastFailure: NetdDiagnosticDetail?` 与 `startDetailed()` / `restartDetailed()`。
3. **正态身份绑定的重启确认与有界 LaunchAgent exit-113 恢复**：
   - `DaemonLaunchAgentController` 通过只读 `launchctl print gui/<uid>/<label>` + `proc_pidinfo(PROC_PIDTBSDINFO)` 采集 `(pid, startSeconds, startMicroseconds)` 正态进程身份（零信号发送，严守 P2-11 F.1）；`NetdRestartConfirmationTarget` 在弹出确认框时捕获具体目标（`.netdSessions` / `.managedRunning` / `.managedStopped` / `.ownedChild`），执行前强校验未变化且绝不因缺失 socket 身份就放行破坏性 `-k`；确认停止态走非破坏性「立即启动」。
   - `recoverMissingServiceAndStart` 在 `exit 113` 时先校验权威状态，重注册失败后先做非破坏性探针（`restarting: false`）保护并发恢复的 job，再有界执行一次 `unregister -> register -> kickstart(restarting: false)`，并在所有成功/失败分支重验 `Task.isCancelled` 与授权状态。
4. **单视图所有者跨四处入口展示 + Direct/MAS IPC 错误溯源**：
   - 全 App 仅由 `NetdNoticeCallout` 统一渲染 `mesh.netdNotices` 与 `mesh.daemonLifecycleFeedback`，复用在 Workbench 顶部条（健康态零高度占位）、设置 → 组网与协作、登录弹窗 `SidebarAccountModalSheet`、两步验证弹窗 `MeshTwoFactorModalSheet`。
   - `MeshIPCClient`（Direct）与 `InProcessMeshIPCClient`（MAS）完整保留通道/解码/桥接故障归属（`AirTTYConnError(stage: .channel)` / `MeshIPCError.decodingFailed` / `MeshIPCError.malformedHTTPResponse`），确保 2FA 提交遇到本地 daemon 或控制通道故障时绝不清空用户 OTP 输入。

---

## 1. 改动文件清单

### 1.1 IPC 通道错误溯源（Direct + MAS）
- `Packages/SSHMonKit/Sources/SSHMonSSHMac/MeshIPC/MeshIPCClient.swift`（289 行）
- `Packages/SSHMonKit/Tests/SSHMonSSHMacTests/MeshCoreTests+DaemonIPC.swift`（446 行）
- `App/macOS/Mesh/InProcessMeshIPCClient.swift`（302 行）

### 1.2 netd 生命周期、LaunchAgent 恢复、通知与视图呈现（macOS App）
- `App/macOS/Mesh/DaemonLaunchAgentController.swift`（403 行）
- `App/macOS/Mesh/NetdNotice.swift`（360 行）
- `App/macOS/Mesh/MeshDaemonController.swift`（468 行）
- `App/macOS/Mesh/MeshDaemonController+Authentication.swift`（276 行）
- `App/macOS/Mesh/MeshDaemonController+DaemonProcess.swift`（184 行）
- `App/macOS/Mesh/MeshDaemonController+DaemonReadiness.swift`（111 行）
- `App/macOS/Mesh/MeshDaemonController+LocalForwards.swift`（115 行）
- `App/macOS/Mesh/MeshDaemonController+NetdLifecycle.swift`（460 行）
- `App/macOS/Mesh/MeshDaemonController+NetdNotices.swift`（255 行）
- `App/macOS/Mesh/MeshDaemonController+NodeManagement.swift`（124 行）
- `App/macOS/Mesh/MeshDaemonController+PeersAndShares.swift`（441 行）
- `App/macOS/App/AppModel+PanelsAndAppearance.swift`（471 行）
- `App/macOS/Mesh/Views/MeshAuthFormSection.swift`（164 行）
- `App/macOS/Mesh/Views/MeshNetworkView.swift`（338 行）
- `App/macOS/Mesh/Views/MeshTwoFactorModalSheet.swift`（253 行）
- `App/macOS/Mesh/Views/NetdNoticeCallout.swift`（256 行）
- `App/macOS/Settings/Account/SidebarAccountModalSheet.swift`（223 行）
- `App/macOS/Workbench/WorkbenchRootView+Sheets.swift`（223 行）
- `App/macOS/Workbench/WorkbenchRootView+Stage.swift`（302 行）
- `App/macOS/Resources/Localizable.xcstrings`（+663 / -0 行，新增 39 个双语词条；2,643 keys，0 缺失 `'en'`）

### 1.3 应用测试迁移与新增确定性测试套件
- 迁移既有测试（15 个文件，全部 ≤ 479 行）：
  - `App/Tests/SSHMonAppTests/AirTTYDaemonStatusTests.swift`
  - `App/Tests/SSHMonAppTests/AirTTYNetdSingleInstanceTests.swift`
  - `App/Tests/SSHMonAppTests/AppleStandardsRemediationTests.swift`
  - `App/Tests/SSHMonAppTests/MacAppStoreSandboxComplianceTests.swift`
  - `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests.swift`
  - `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+LaunchAgentRegister.swift`
  - `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Process.swift`
  - `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+Regression.swift`
  - `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+RunModes.swift`
  - `App/Tests/SSHMonAppTests/MacOSAuthAndTwoFactorUXTests.swift`
  - `App/Tests/SSHMonAppTests/MacOSOptimizationRegressionTests.swift`
  - `App/Tests/SSHMonAppTests/MeshHostSSHAppTests.swift`
  - `App/Tests/SSHMonAppTests/MeshNodeManagementAppTests.swift`
  - `App/Tests/SSHMonAppTests/TerminalPerformanceBaselineBench+Pipeline.swift`
  - `App/Tests/SSHMonAppTests/TestSupport/AirTTYNetdLifecycleTestSupport.swift`
- 新增确定性回归测试与测试支撑（5 个文件，全部 ≤ 494 行，零编译警告）：
  - `App/Tests/SSHMonAppTests/TestSupport/NetdNoticeTestSupport.swift`（481 行）
  - `App/Tests/SSHMonAppTests/NetdNoticeAuthLifecycleTests.swift`（494 行）
  - `App/Tests/SSHMonAppTests/NetdNoticeVisibilityUITests.swift`（482 行）
  - `App/Tests/SSHMonAppTests/NetdNoticeRecoveryAndFeedbackTests.swift`（265 行）
  - `App/Tests/SSHMonAppTests/NetdNoticeRestartAndFeedbackTests.swift`（220 行）
- 附带清理的本阶段既有测试缺陷（独立提交 `cfc7cd06`，经 `#88` 批准）：
  - `App/Tests/SSHMonAppTests/JumpToLatestPrototypeTests.swift`（138 行）：改用显式 1× 8-bit RGBA `NSBitmapImageRep`（`bitmap.size = canvas`，显式 `pixelsWide`/`pixelsHigh`），消除 2× Retina 显示器下 `bitmapImageRepForCachingDisplay(in:)` 导致的 `1960 != 980` / `1240 != 620` 误报，并同时校验逻辑点尺寸与像素尺寸。

### 1.4 文档与审查日志
- `docs/refactor/BACKLOG.md`（保留 `NETD-single-instance` & `P2-08c` 可见性项待主干合入销项，补充跨路径 `SMAppService` 重复注册独立追踪项）
- `docs/refactor/dispatch/NETD-notice-visibility-review{1..10}-codex.last.md`
- `docs/refactor/cards/NETD-notice-visibility.result.md`

---

## 2. 已删除旧符号与零命中验证

已彻底删除旧接口并完成全部调用方迁移：
- `MeshDaemonController.BannerSource`
- `MeshDaemonController.bannerMessage` / `bannerIsError` / `bannerSource`
- `MeshDaemonController.setBanner(_:isError:source:)` / `clearBanner()`
- `MeshDaemonController.restartNetd(confirmed notice: NetdNotice)`（替换为类型安全 `restartNetd(confirmed target: NetdRestartConfirmationTarget)`）
- `DaemonLaunchAgentController.lastError`（替换为语义 `lastFailure: NetdDiagnosticDetail?`）
- `DaemonLaunchAgentController.start()` / `DaemonLaunchAgentController.restart()`（布尔包装，替换为 `startDetailed()` / `restartDetailed()`）
- `DaemonLaunchAgentFailure`（合并至 `NetdDiagnosticDetail`）

零命中检查命令（`rg` 在沙盒内不可用，用等效 `grep -rnE` 验证）：
```sh
grep -rnE '\b(BannerSource|clearBanner|bannerSource|bannerMessage|bannerIsError|setBanner|DaemonLaunchAgentFailure)\b|restartNetd\(confirmed notice' App/
# 仅剩无关的 SSHIdentities* 视图局部变量 bannerMessage，MeshDaemonController 与 LaunchAgent 旧符号均为 0 命中

grep -rn 'launchAgent.*\.lastError\|DaemonLaunchAgentController.*lastError' App/
# ZERO_HITS_LAUNCH_AGENT_LAST_ERROR
```

---

## 3. 行为对照表与确认目标绑定核验

| 旧行为 / 缺陷场景 | 新位置（文件:行） | 覆盖测试 |
| --- | --- | --- |
| 登录/注册遇不兼容或无响应 netd 静默结束无任何反馈 | `MeshDaemonController+NetdLifecycle.swift:37-90`, `MeshDaemonController+Authentication.swift:52-135`, `SidebarAccountModalSheet.swift:64-78` | `NetdNoticeAuthLifecycleTests.testAuthenticateBlockedByIncompatibleNetdRecoversViaRenegotiationAndLogout` / `testAuthenticateBlockedByManagedStartupTimeoutExposesUnresponsiveNotice` / `testAuthenticateBlockedByChildStateDirectoryLockExposesLockedNotice` |
| 并发 `silent: false` 登录合并到进行中 `silent: true` ensure 吞错 | `MeshDaemonController+DaemonProcess.swift:13-45`, `MeshDaemonController+NetdLifecycle.swift:69-90` | `NetdNoticeAuthLifecycleTests.testCoalescedSilentEnsureDoesNotSwallowErrorForConcurrentLogin`（Direct + MAS 双轨精确断言） |
| 2FA 提交遇到本地 daemon / 控制通道 / 桥接异常误清空 OTP 或无反馈 | `MeshIPCClient.swift:12-18,227-243`, `InProcessMeshIPCClient.swift:232-271`, `MeshDaemonController+Authentication.swift:110-130,231-246`, `MeshTwoFactorModalSheet.swift:46-62,109-113` | `MeshCoreTests+DaemonIPC.swift` + `NetdNoticeAuthLifecycleTests.testTwoFactorPreservesErrorProvenanceAcrossMASInProcessAndDirectAdapters`（MAS 6 场景 + Direct `/hello` & 登录态 JSON 损坏 / 缺失 `AirTTY-Instance` 通道错 / HTTP 500） |
| Workbench 主界面看不到挂起重启 / 后台授权 / 更新通知，且健康态不得占高度 | `WorkbenchRootView+Stage.swift:29-35`, `NetdNoticeCallout.swift:1-256` | `NetdNoticeVisibilityUITests.testWorkbenchSurfacesNoticesLifecycleActionFailuresNarrow420ptWrappingAndZeroHealthyHeight` |
| `SMAppService.status == .enabled` 但 `launchd` 无 job（`kickstart` 退出码 `113`）死循环 | `DaemonLaunchAgentController.swift:267-388`, `MeshDaemonController+NetdLifecycle.swift:143-164` | `MacDaemonLifecycleTests+LaunchAgentRegister.swift` + `NetdNoticeRecoveryAndFeedbackTests.swift` |
| 确认重启需在弹窗时捕获目标、执行前强校验身份且不盲发 `-k` | `NetdNotice.swift:250-350`, `MeshDaemonController+NetdNotices.swift:64-187`, `NetdNoticeCallout.swift:35-48` | `NetdNoticeRestartAndFeedbackTests.swift` + `NetdNoticeRecoveryAndFeedbackTests.swift` + `MacDaemonLifecycleTests+Process.swift` |
| 中英文热切换导致已保留通知/诊断/确认弹窗残留中文 | `NetdNotice.swift:18-104,199-314`, `Localizable.xcstrings`（+39 双语词条） | `NetdNoticeVisibilityUITests.testLiveLanguageSwitchToEnglishTranslatesNoticesTransportFeedbackAndConfirmations` |

---

## 4. `AGY-CODE-RULES.md` §2 逐条自查与锁体审计

### 4.1 §2 补丁模式自查
- **绕过所有权**（关联对象、全局注册表、扩展偷挂状态、swizzle）：**无命中**。所有状态归各自所有者（`MeshDaemonController`、`DaemonLaunchAgentController`、`NetdNotice` / `NetdRestartConfirmationTarget`）。
- **豁免与特例**（`isTesting`、预览分支、单场景布尔豁免）：**无命中**。所有测试依赖通过正规协议注入（`MeshIPCClientProtocol`、`DaemonLaunchAgentServicing`、in-process bridge closure）。
- **事后对账**（`didSet` 监听补修状态）：**无命中**。展示态与按钮文案全部为派生值。
- **可选依赖 + 回退 / 新旧并存**：**无命中**。旧合并 banner、旧 `lastError`、旧布尔 `start()`/`restart()`、旧 `restartNetd(confirmed notice:)` 已全量删除。
- **吞错**（新增 `try?` / 空 `catch`）：生产代码 **无新增**（既有 best-effort 刷新 peers `try?` 未扩大；仅测试 `addTeardownBlock` 清理临时 scratch 目录保留 `try?`）。
- **暂态拼凑**：**无命中**。确认目标在 `prepareRestartConfirmation(for:)` 单点捕获并在 `restartNetd(confirmed:)` 单点原子校验。
- **测试补丁**（`sleep` / `Task.yield()`）：新增与修改的测试代码 **零新增 `sleep` / `Task.yield()`**（均使用确定性 `AsyncStream` / `NetdStatusRequestGate` 请求屏障与有限步主线程 layout/CATransaction 刷新）。

### 4.2 新增与修改的锁体审计（严格不调用外部回调/UI）
1. `App/Tests/SSHMonAppTests/TestSupport/AirTTYNetdLifecycleTestSupport.swift`（`AirTTYMockLaunchAgentService.state` `OSAllocatedUnfairLock`）：锁内仅读写状态字段与记录单一 `events` 历史，所有外部操作与错误抛出均在锁外执行。
2. `App/Tests/SSHMonAppTests/TestSupport/NetdNoticeTestSupport.swift`：
   - `NetdStatusRequestGate.count`（`OSAllocatedUnfairLock`）：锁内仅自增并返回整数计数；continuation `yield` 在锁外。
   - `ControlledAuthIPCClient.lock`（`NSLock`）：锁内仅读写字段、提取 handler / waiter 副本；`refreshPeersWaiters` 的 `yield` / `finish` 及 `restartHandler` 调用均在锁外执行。
   - `ScriptedExit113TransitionService.state`（`OSAllocatedUnfairLock`）：锁内仅更新 `status` 与 `events` 数组；`AsyncStream` continuation `yield` / `finish` 在锁外执行。
3. `App/Tests/SSHMonAppTests/NetdNoticeAuthLifecycleTests.swift`（`scenarioState`、`seen`、`syncCounter` `OSAllocatedUnfairLock`）：锁内仅做纯值类型/数组读写，零外部调用。

---

## 5. 测试与验证结果摘要

### 5.1 全量双轨验收门禁（`HEAD cfc7cd06`，串联执行，从当前源码构建 netd 夹具，零外部夹具）

1. **Direct 轨道全量门禁**（`./scripts/test-all.sh`）：
   - **归档 Summary 路径**：`docs/refactor/phase-2-evidence/p2-08/gates/netd-notice-direct-20261226-143641-5633.summary.txt`（原始工作树产物：`.build/test-all/20261226-143641-5633/summary.txt`）
   - **结论**：**`PASS`**（退出码 `0`，标记：无，源码一致性：**一致**，总耗时 `8m54s`）
   - **步骤全绿**：`apple-standards`（2,643 keys / 0 缺失 `'en'`）、`data-isolation`、`unwired-hooks`（151 scanned / 139 wired / 12 allowlisted）、`go-file-size`、`go-vet`、`go-test`、`go-race`、`swift-sshmonkit`、`swift-swiftterm`、`netd-fixture`、`macos-app`、`ios-build`、`ios-tests`、`required-tests` 全部 **PASS**。
   - **完整测试计数**：
     - `go-test`：**2,156 通过 / 0 失败**（跳过 2，无测试包 4）
     - `go-race`：**1,253 通过 / 0 失败**（跳过 1）
     - `swift-sshmonkit`：**1,256 通过 / 0 失败**（跳过 2）
     - `swift-swiftterm`：**312 通过 / 0 失败**（跳过 7）
     - `macos-app`：**655 通过 / 0 失败 / 0 跳过**（含全部新增 `NetdNoticeVisibilityUITests` 4/4、`NetdNoticeAuthLifecycleTests`、`NetdNoticeRecoveryAndFeedbackTests`、`NetdNoticeRestartAndFeedbackTests`、`JumpToLatestPrototypeTests` 5/5 及全部 5 个 Direct 必跑真 netd 用例）
     - `ios-tests`：**179 通过 / 0 失败 / 0 跳过**

2. **MAS 轨道全量门禁**（`./scripts/test-all.sh --track mas`）：
   - **归档 Summary 路径**：`docs/refactor/phase-2-evidence/p2-08/gates/netd-notice-mas-20261226-145607-39064.summary.txt`（原始工作树产物：`.build/test-all/20261226-145607-39064/summary.txt`）
   - **结论**：**`PASS`**（退出码 `0`，标记：无，源码一致性：**一致**，总耗时 `7m44s`）
   - **步骤全绿**：全部 14 个门禁步骤 **PASS**，含全部 2 个 MAS 必跑沙盒 C-bridge / in-process 用例。
   - **完整测试计数**：
     - `go-test`：**2,156 通过 / 0 失败**（跳过 2，无测试包 4）
     - `go-race`：**1,253 通过 / 0 失败**（跳过 1）
     - `swift-sshmonkit`：**1,256 通过 / 0 失败**（跳过 2）
     - `swift-swiftterm`：**312 通过 / 0 失败**（跳过 7）
     - `macos-app`：**587 通过 / 0 失败 / 0 跳过**
     - `ios-tests`：**179 通过 / 0 失败 / 0 跳过**

### 5.2 Codex 只读对抗审查历程（`gpt-6.3-astra`, `model_reasoning_effort=high`, `-s read-only`）
- R1–R6 (`NETD-notice-visibility-review{1..6}-codex.last.md`): `REQUEST_CHANGES`（从 P0:1/P1:6/P2:3 逐轮结构性收敛至 P0:0/P1:0/P2:1）
- R7 (`NETD-notice-visibility-review7-codex.last.md`): **`APPROVE — P0: 0 | P1: 0 | P2: 0`**（主体代码、HIG 5 维度、卫生与源码指纹全部通过）
- R8 (`NETD-notice-visibility-review8-codex.last.md`): `REQUEST_CHANGES — P0: 0 | P1: 0 | P2: 2`（指出测试辅助 `NetdNoticeTestSupport` 中 `isAccessibilityEnabled?() ?? true` 与 `NSButton.performClick` 旁路弱化断言）
- R9 (`NETD-notice-visibility-review9-codex.last.md`): **`APPROVE — P0: 0 | P1: 0 | P2: 0`**（关闭 R8 两项 P2，确认 `2ba1f52f` 零断言弱化）
- R10 (`NETD-notice-visibility-review10-codex.last.md`): **`APPROVE — P0: 0 | P1: 0 | P2: 0`**（确认 `cfc7cd06` 跨 1×/2× 显示器 1× RGBA 位图确定性修复）

---

## 6. 遗留与架构说明

1. **BACKLOG 销项**：
   - 双轨全量验收已全部 PASS 并已合入 `refactor/p1-03`（合入提交 `43543ff7`）；`docs/refactor/BACKLOG.md` 中 `NETD-single-instance` 与 `P2-08c` 的 Workbench 可见性条项已销项关闭。
   - `docs/refactor/BACKLOG.md` 中同一 `SMAppService` 标识符跨不同 `.app` 路径重复注册导致的旧 bundle 残留问题（超出本卡范围）继续独立登记追踪。
2. **已知架构前提（已在 R4–R7 审查记录中明确）**：
   - macOS `launchctl print` 身份观测与随后按 label 发起的 `launchctl kickstart` 属于两次独立外部系统调用（无内核原子 PID-bound kickstart API），当前通过捕获 `(pid, startSeconds, startMicroseconds)` 并在确认执行前复核、禁止缺失身份触发 `-k` 及停止态非破坏性启动将风险收窄至最小。
3. **提交栈（分支 `swarm-netd-notice-fix-cb332163`，基于 `5f6962a8`，未合入主干/未推送）**：
   - `4c171071`: `feat(netd-ipc): preserve Direct and MAS control-channel error provenance`
   - `0df83bf1`: `feat(macos-mesh): unify netd notice/lifecycle ownership, LaunchAgent exit-113 recovery, and surface NetdNoticeCallout`
   - `da82d1b1`: `test(macos-mesh): migrate app tests and add deterministic netd notice, auth provenance, and LaunchAgent recovery suites`
   - `d67908e3`: `docs(refactor): add NETD-notice-visibility Codex R1-R7 verdicts, BACKLOG note, and result report`
   - `2ba1f52f`: `test(macos-mesh): activate SwiftUI AX tree and order offscreen windows in NetdNoticeVisibilityUITests`
   - `cfc7cd06`: `test(p2-07): make JumpToLatestPrototypeTests bitmap deterministic across display scales`
   - `fb3086c6`: `docs(refactor): record NETD-notice-visibility Codex R8-R10 verdicts and dual-track PASS acceptance`
   - 主干合入提交（`refactor/p1-03`）：`43543ff7`（`merge NETD-notice-visibility: orthogonal daemon lifecycle feedback, global NetdNoticeCallout, exit-113 recovery, and scale-independent P2-07 snapshot test`）。
