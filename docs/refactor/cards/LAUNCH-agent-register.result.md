# LAUNCH-agent-register · 结果

卡的方案就是这次的做法：注册与否只在 `DaemonLaunchAgentController.ensureRegistered()` 判断一次。不是 `.enabled`、也不是 `.requiresApproval` 就调用 `register()`。调用方不另加判断。`register()` 抛错时，原有的 `resolveRunMode` 已经把 `error.localizedDescription` 放进「无法启用后台运行：…」，这次让 `.notFound` 真正走到注册，抛错才能显示系统原文，而不是停在「登录项未能启用」。

## 改动

| 文件 | 行 | 内容 |
| --- | --- | --- |
| `App/macOS/Mesh/DaemonLaunchAgentController.swift` | 148–176 | `ensureRegistered()` 的唯一状态判断。161–166：`.enabled`、`.requiresApproval` 直接返回；`.notRegistered`、`.notFound`、`.unsupportedInSandbox`、`.unknown` 都调用 `register()`。抛错仍写入 `lastError` 并原样抛出。plist 未打包时仍返回 `.notFound`，不调用 `register()`（157–159）。 |
| `App/Tests/SSHMonAppTests/MacDaemonLifecycleTests+LaunchAgentRegister.swift` | 1–159 | 新增 5 个用例（见下）。 |

未改调用方。接线本来就只有一处：

- `MeshDaemonController+NetdLifecycle.swift:186` 调用 `ensureRegistered()`。
- 同文件 187–189：抛错时提示为 `cleanLabel(error.localizedDescription)`，也就是系统错误原文。
- 同文件 191–200：注册没有抛错、但结果仍不是 `.enabled` / `.requiresApproval` 时，继续显示「登录项未能启用」并随 App 运行。这是注册之后的运行模式，不是第二处「要不要注册」。
- `MeshDaemonController+NetdNotices.swift:92–94`：`retryBackgroundRegistration()` 再跑一次 ensure，因此「重试」走同一处判断。

`.notFound` 在 direct 轨道上会注册。`.unknown` 以前会跳过注册；按本卡语义现在也会注册。真实的 `SystemDaemonLaunchAgentService` 只在 MAS 编译分支返回 `.unsupportedInSandbox`，而 MAS 在 `ensureRegistered()` 152–155 行直接返回，不会进入上面的 switch。

## 删除的符号

无。没有新旧两套注册路径。

旧判断已不存在：

```sh
rg -n 'refreshStatus\(\) == \.notRegistered' App Packages
```

零命中。

## 用户可见行为

| 行为 | 位置 | 测试 |
| --- | --- | --- |
| 已打包、状态 `.notFound`，注册后 `.enabled`：托管模式，kickstart 一次，不再注册 | `DaemonLaunchAgentController.swift:161–175`，`MeshDaemonController+NetdLifecycle.swift:192–194` | `testEnsureRegisteredTreatsBundledNotFoundAsNeedingRegistration`，`testNotFoundAgentRegistersAndRunsManaged` |
| 已打包、状态 `.notFound`，注册后 `.requiresApproval`：随 App 运行，提示等待批准；再次 ensure 不注册 | 同上，运行模式在 `MeshDaemonController+NetdLifecycle.swift:195–197` | `testNotFoundAgentRegistersIntoApprovalAndDoesNotRegisterAgain` |
| 一开始就是 `.requiresApproval`：不调用 `register()` | `DaemonLaunchAgentController.swift:162–163` | `testRequiresApprovalDoesNotRegisterAgain`（改前已通过），`testManagedModeAwaitingApprovalShowsTheNoticeAndRunsWithTheApp`，`testApprovalDoesNotHideAPendingRestart` |
| `register()` 抛错：提示含错误原文；「重试」再注册一次，成功后改为托管 | 抛错 `DaemonLaunchAgentController.swift:169–172`；提示 `MeshDaemonController+NetdLifecycle.swift:187–189`；重试 `MeshDaemonController+NetdNotices.swift:92–94` | `testNotFoundRegistrationFailureShowsTheSystemErrorAndRetryRegistersAgain`，原 `testRegistrationFailureShowsTheReasonAndRetryRegistersAgain`（`.notRegistered`） |
| 未打包 plist、数据根被覆盖、已启用后再 ensure、随 App 的子进程交接 | 未改 | `testLaunchAgentControllerRegistrationStates`，`testOverriddenDataRootRunsWithTheAppAndNeverAsksLaunchd`，`testManagedModeKickstartsTheEnabledAgentAndUsesItsNetd`，以及本类其余原有用例 |

## 测试

### RED

改生产代码之前：

```sh
/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/MacDaemonLifecycleTests/testEnsureRegisteredTreatsBundledNotFoundAsNeedingRegistration -only-testing:SSHMonAppTests/MacDaemonLifecycleTests/testNotFoundAgentRegistersAndRunsManaged -only-testing:SSHMonAppTests/MacDaemonLifecycleTests/testNotFoundAgentRegistersIntoApprovalAndDoesNotRegisterAgain -only-testing:SSHMonAppTests/MacDaemonLifecycleTests/testRequiresApprovalDoesNotRegisterAgain -only-testing:SSHMonAppTests/MacDaemonLifecycleTests/testNotFoundRegistrationFailureShowsTheSystemErrorAndRetryRegistersAgain
```

`rc=65`。5 个测试，32 处失败。日志：`/tmp/airtty-app.KgTMcS/xcodebuild.log`。

失败原因与现象一致：`registerCalls` 为 0，状态停在 `.notFound`，运行模式为 `.withApp`，提示是「无法启用后台运行：登录项未能启用」；点重试后 `registerCalls` 仍为 0。`testRequiresApprovalDoesNotRegisterAgain` 在改前就通过（当时除 `.notRegistered` 外都会跳过注册）。

### GREEN

```sh
/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/MacDaemonLifecycleTests
```

`rc=0`。`MacDaemonLifecycleTests` 39 个测试，0 失败（原有 34 个 + 新增 5 个）。日志：`/tmp/airtty-app.BIjZkT/xcodebuild.log`。

### 收尾

```sh
./scripts/test-all.sh --only app
```

结论 **PARTIAL**（`--only` 的标记；所选步骤均为 PASS，退出码 0）。summary：`.build/test-all/20261224-163632-10623/summary.txt`。

- `netd-fixture` PASS
- `macos-app` PASS：606 通过，0 失败，0 跳过
- `required-tests` PASS（direct 上未选的 Go / SSHMonKit 用例为 NOT-EVALUATED）

```sh
./scripts/test-all.sh --only standards
```

结论 **PARTIAL**（同上）。summary：`.build/test-all/20261224-163615-5550/summary.txt`。

- `apple-standards`、`data-isolation`、`unwired-hooks`、`go-file-size` 均为 PASS

这两次都不是全量 `./scripts/test-all.sh`，不能当作全库验收 PASS。

## 自查（AGY-CODE-RULES 第 2 节）

- 绕过所有权：无。没有关联对象、新单例、全局缓存、扩展挂状态、反射或 swizzle。注册决定只在 `ensureRegistered()`。
- 豁免与特例：无新布尔参数、环境变量分支或测试专用生产分支。原有 `#if SSHMON_MAS` 提前返回未改。
- 事后对账：无 `didSet` / reconcile。
- 可选依赖与双路径：无。旧的「仅 `.notRegistered` 才注册」已删掉，没有开关。
- 吞错：无新的 `try?` 或空 `catch`。注册失败记下 `lastError` 后把原错误抛出。
- 暂态拼凑：无新的中间状态。
- 测试：没有 `Task.yield()` 或 `sleep`。断言的是注册次数、注册后的状态、运行模式、提示原文和「重试」再次注册。

锁：没有新增或修改锁体。`ensureRegistered()` 在 MainActor 上读服务状态并调用 `register()`，不持有锁。

文件行数：`DaemonLaunchAgentController.swift` 219 行；`MacDaemonLifecycleTests+LaunchAgentRegister.swift` 159 行。

## 质询 / 未完成

无质询。未在已签名的 App 里再打开一次系统设置「允许在后台」；本卡验收是 mock 下的确定性测试。
