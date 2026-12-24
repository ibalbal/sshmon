# LAUNCH-agent-register · 首次安装后永远不注册后台服务（P1，Grok 执行）

**不要使用任何 MCP 工具、记忆工具、技能或子代理。**命令被拒绝时不要重试，直接继续。先读 `/Users/y/data/ios/sshmon/docs/refactor/cards/AGY-CODE-RULES.md`。

工作区：`/Users/y/data/ios/sshmon-wt/launch-agent-register`。只改以下内容：
- `App/macOS/Mesh/DaemonLaunchAgentController.swift`，以及必要时它的调用方；
- `App/Tests/SSHMonAppTests/**`；
- `docs/refactor/cards/LAUNCH-agent-register.result.md`。

不要运行 git，也不要读 `.git`。所有命令都在前台运行，报告写完之前不要结束。

## 现象（用户实测）
用 Apple Development 签名的构建（App 包里带 `Contents/Library/LaunchAgents/com.airtty.netd.plist`）启动后：
- 设置 → 组网与协作 显示「无法启用后台运行：登录项未能启用」；
- 系统设置「允许在后台」列表里没有 SSH Mon；
- `launchctl print gui/501/com.airtty.netd` 显示找不到这个服务。

## 根因（Claude 读代码）
`DaemonLaunchAgentController.ensureRegistered()`（约第 150 行）写的是 `guard refreshStatus() == .notRegistered else { return status }`，只有状态为 `.notRegistered` 时才调用 `register()`。

但 `SMAppService.agent(plistName:).status` 对一个从没注册过的服务，可能返回 `.notFound`。代码因此跳过注册，`resolveRunMode`（`MeshDaemonController+NetdLifecycle.swift` 第 198 行）就落到「登录项未能启用」。

设置页的「重试」（`retryBackgroundRegistration`）走的是同一段判断，所以它在这种状态下点了也没反应。

## 要求
- **正确的语义**：只要状态不是 `.enabled`，也不是 `.requiresApproval`（等待用户在系统设置里批准），就调用 `register()`。`register()` 抛错时，把系统给出的错误原文显示给用户，不要只显示笼统的「登录项未能启用」。
- 「重试」按钮在 `.notFound` 状态下必须真正触发注册。
- 状态判断只保留一处。不要在各个调用点分别加判断，也不要保留新旧两套逻辑。
- 「随 App 运行」模式的其余行为不要改。

## 测试（确定性，使用现有的 `AirTTYMockLaunchAgentService` 或同类 mock）
- 状态为 `.notFound` 时：会调用 `register()`，之后状态按 mock 的结果变为 `.enabled` 或 `.requiresApproval`，运行模式相应变为 `.managed` 或「等待批准」的提示。
- 状态为 `.requiresApproval` 时：不重复调用 `register()`。
- `register()` 抛错时：提示中包含错误原文；点「重试」会再注册一次。
- 原有的 MacDaemonLifecycleTests 保持通过。
- 定向测试命令：`/Users/y/data/ios/sshmon/.build/grok-tools/xctest.sh direct -only-testing:SSHMonAppTests/<类>/<方法>`。收尾再跑 `./scripts/test-all.sh --only app` 和 `./scripts/test-all.sh --only standards`。

## 报告
写到 `docs/refactor/cards/LAUNCH-agent-register.result.md`，内容包括：
- 改动（文件:行）；
- 删除的符号；
- 测试命令与 summary 路径。
