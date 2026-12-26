# NETD-notice-visibility 交付报告

- **任务来源**：Swarm Board `#75`（静默登录 / `NetdNoticeCallout` 不可见缺陷，源自 `HandsOnSignedD` `#72` 与 `docs/refactor/BACKLOG.md` `NETD-single-instance` / `P2-08c`）+ `#77`（LaunchAgent `SMAppService.status == .enabled` 但 `launchctl kickstart` 退出码 `113` 死循环恢复缺陷，源自 `#76`）
- **分支 / 基线**：`swarm-netd-notice-fix-cb332163`（基于 `refactor/p1-03` `5f6962a83684b5291e85c2640d673dd02b9669a1`）
- **Codex 只读对抗审查结论**：Round 7 **`APPROVE — P0: 0 | P1: 0 | P2: 0`**（模型 `gpt-6.3-astra`，`model_reasoning_effort=high`，`-s read-only`；各轮完整审查结论见 `docs/refactor/dispatch/NETD-notice-visibility-review{1..7}-codex.last.md`）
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
  - `App/Tests/SSHMonAppTests/TestSupport/NetdNoticeTestSupport.swift`（493 行）
  - `App/Tests/SSHMonAppTests/NetdNoticeAuthLifecycleTests.swift`（494 行）
  - `App/Tests/SSHMonAppTests/NetdNoticeVisibilityUITests.swift`（482 行）
  - `App/Tests/SSHMonAppTests/NetdNoticeRecoveryAndFeedbackTests.swift`（265 行）
  - `App/Tests/SSHMonAppTests/NetdNoticeRestartAndFeedbackTests.swift`（220 行）

### 1.4 文档与审查日志
- `docs/refactor/BACKLOG.md`（保留 `NETD-single-instance` & `P2-08c` 可见性项待双轨实机门禁验收，补充跨路径 `SMAppService` 重复注册独立追踪项）
- `docs/refactor/dispatch/NETD-notice-visibility-review{1..7}-codex.last.md`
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

> **执行环境说明**：因用户正在本机进行 `HandsOnSignedD` 真机实测，按 `#75` 约束本轮**未运行**会弹窗抢焦点的 macOS App GUI `xcodebuild test`，仅执行无头门禁、SwiftPM 全量套件与双轨 `xcodebuild build-for-testing` 编译校验。

### 5.1 无头门禁与 SwiftPM 测试（`./scripts/test-all.sh --only standards,swift`）
- **Summary 路径**：`.build/test-all/20261226-120100-98275/summary.txt`
- **结论**：`PARTIAL`（exit 0，源码快照起止**完全一致 / 非 STALE**，已由 Codex R7 独立重算 SHA-256 核验匹配当前树）
  - `apple-standards`：**PASS**（macOS `Localizable.xcstrings` 2,643 keys / **0 缺失 `'en'`**；所有 Swift 源码 ≤ 500 行；所有改动 macOS SwiftUI 视图 ≤ 350 行）
  - `data-isolation`：**PASS**
  - `unwired-hooks`：**PASS**（151 scanned, 139 wired, 12 allowlisted across 798 files）
  - `go-file-size`：**PASS**
  - `swift-sshmonkit`：**PASS**（**1,256 通过，0 失败，2 跳过**；含更新的 Direct `/hello` 通道错误回归用例及必跑真 netd 集成测试 `testPlanPTYRoundTripAndExecAgainstRealNetd`）
  - `swift-swiftterm`：**PASS**（**312 通过，0 失败，7 跳过**）
  - `required-tests`（已选步骤）：**PASS**

### 5.2 双轨 macOS 编译校验（headless `xcodebuild build-for-testing`）
- **Direct 轨道**（`SSHMON_MAS_BUILD=NO`，`.build/XcodeDerivedData`）：`** TEST BUILD SUCCEEDED **`（0 errors，本卡新增/改动文件 **0 warnings**）
- **MAS 轨道**（`SSHMON_MAS_BUILD=YES`，`.build/XcodeDerivedData-mas`）：`** TEST BUILD SUCCEEDED **`（0 errors，本卡新增/改动文件 **0 warnings**）

### 5.3 Codex 只读对抗审查历程（`gpt-6.3-astra`, `model_reasoning_effort=high`, `-s read-only`）
- R1 (`NETD-notice-visibility-review1-codex.last.md`): `REQUEST_CHANGES — P0: 1 | P1: 6 | P2: 3`
- R2 (`NETD-notice-visibility-review2-codex.last.md`): `REQUEST_CHANGES — P0: 1 | P1: 7 | P2: 1`
- R3 (`NETD-notice-visibility-review3-codex.last.md`): `REQUEST_CHANGES — P0: 1 | P1: 5 | P2: 2`
- R4 (`NETD-notice-visibility-review4-codex.last.md`): `REQUEST_CHANGES — P0: 0 | P1: 2 | P2: 3`（P0 彻底闭环）
- R5 (`NETD-notice-visibility-review5-codex.last.md`): `REQUEST_CHANGES — P0: 0 | P1: 2 | P2: 2`（Apple HIG 5 维度 PASS，生产代码 0 P0 / 0 P1）
- R6 (`NETD-notice-visibility-review6-codex.last.md`): `REQUEST_CHANGES — P0: 0 | P1: 0 | P2: 1`
- R7 (`NETD-notice-visibility-review7-codex.last.md`): **`APPROVE — P0: 0 | P1: 0 | P2: 0`**（全量生产、HIG、卫生与源码指纹核验通过）

---

## 6. 未完成项与后续动作（待用户暂停实测后执行）

1. **macOS App GUI 测试与完整双轨门禁（待用户暂停 `HandsOnSignedD` 后由 `@verifier` / 统筹放行执行）**：
   - `./scripts/test-all.sh`（Direct 轨道全量 PASS，运行全部新增 `NetdNotice*` 与迁移的 `MacDaemonLifecycleTests*` 等 App 测试，并核验实渲染对比度、420pt 几何框、VoiceOver 与热切换语言表现）
   - `./scripts/test-all.sh --track mas`（MAS 轨道全量 PASS）
2. **BACKLOG 销项时机**：
   - `docs/refactor/BACKLOG.md:201,299`（`NETD-single-instance` 与 `P2-08c` 的 Workbench 可见性条项）按纪律保持打开，待上述双轨门禁实际跑绿后统一销项。
   - `docs/refactor/BACKLOG.md:300`（同一 `SMAppService` 标识符跨不同 `.app` 路径重复注册导致的旧 bundle 残留问题，超出本卡范围）已独立登记追踪。
3. **已知架构前提（已在 R4–R7 审查记录中明确）**：
   - macOS `launchctl print` 身份观测与随后按 label 发起的 `launchctl kickstart` 属于两次独立外部系统调用（无内核原子 PID-bound kickstart API），当前通过捕获 `(pid, startSeconds, startMicroseconds)` 并在确认执行前复核、禁止缺失身份触发 `-k` 及停止态非破坏性启动将风险收窄至最小。
