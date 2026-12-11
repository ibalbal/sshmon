你是 Codex，执行 AirTTY 重构任务 **P1-05 5f 阶段一：删除收尾 + BACKLOG 结清 + MAS 本机终端根因修复与文件夹授权原型**。这是 P1-05 的最后一步。

**执行方说明**
- HEAD 为 `ee36f7e`，工作区干净。不要 commit。
- 允许修改：`App/**`、`Packages/SSHMonKit/**`、`SSHMon.xcodeproj/project.pbxproj`、`scripts/unwired-allowlist.txt`、`scripts/` 下的文件行数豁免表（只允许减少条目）、`mesh/**`（仅限下文 B 组列出的内容）、`docs/refactor/design/mas-local-terminal/**`、`docs/refactor/phase-1-evidence/p1-05f-*`、`docs/refactor/cards/P1-05.progress.md`、`docs/refactor/BACKLOG.md`（只把已完成的行标为 ✅）。不得修改 P1-00，它由 Claude 维护。
- 磁盘空间有限：构建目录统一放在 `.build/p1-05f*`，测试结束后删掉用完的 xcresult。
- 本卡分 A、B、C 三组，文件集互不重叠，可以拆给子代理并行执行。由主代理负责合并，并跑总测试。

## 先读
1. `docs/refactor/cards/P1-05.md` 的 §5f 和 DoD。
2. `docs/refactor/BACKLOG.md` 中目标为「P1-05 5f」的 7 行。
3. `docs/refactor/cards/P1-00-interface.md` 的 §8 Q14（信任作用域）。
4. PLAN §5.2、§5.3，以及 `.claude/skills/apple-design/SKILL.md`（C 组原型要用）。

## A · 删除（P1-05.md §5f）
对照 §5f 的清单逐项处理。下面是 Claude 在 `ee36f7e` 上统计的剩余项，以你实测为准：
- 符号：`ReconnectPolicy`（Swift 版）、`resetHostTrust`、`SSHKnownHostsStore` 的写入职责、`SSHAuthenticationBroker`、`SSHEphemeralAgentServer*`、`SSHHandshakeLimiter`。后三个先查调用方：逻辑已经在 Go 的就删；仍有独立用途的，在结果中逐条说明理由，并给出它的调用方。
- 目录与文件：`NativeSSH/`（5 个文件）和 `InProcessSSH/`（3 个文件，加上 `InProcessSSHBackendTests.swift`）整个删除。`SSHInProcessCoreBackend` 中仍有用的部分先并入 `CBridgeTransport`，再删除。`SSHArguments.swift`、`SSHJumpTransport.swift`、`SSHInteractiveConnection.swift`、`SSHUserConfigProxyProbe.swift` 也删除。
- 字符串：`dial-tcp`、`direct-dial`、`/v1/ssh/`。
- `onPendingDaemonUpgrade`，以及 `scripts/unwired-allowlist.txt` 中已经清除的条目。
- §5f 中「3g 兼容审计交给 Swift 的项」：`SSHConnectionConfiguration` 的单跳配置、`SSHConnectionProbeReport` 的跳板诊断、旧凭据键、端口转发响应回退。
- 引用这些符号的测试一并删除，或改为测试新路径，不得为了保留旧测试而留下旧代码。
- 验收：§5f 列出的每个符号和字符串，`git grep -w`（字符串用 `git grep -F`）在 `App/` 和 `Packages/` 下结果为 0，注释也算在内。

## B · BACKLOG 结清（逐行，完成后在 BACKLOG 中标 ✅）
1. **设置页 3 秒轮询**（`MeshDaemonController.pollTask`）：改为订阅 netd 事件，状态变化时才刷新，删除 `pollTask`。如果 netd 现有的 SSE 不发相关状态，先在结果中列出缺少哪个事件，写进「质询」，不要自己新增 Go 事件。
2. **`publishControlSocket` 简化**（`mesh/netd/control_unix.go`）：改为 `net.ListenUnix`（临时路径）→ chmod 0600 → rename。处理 `rand.Read` 的返回值，删除多余的 `tempName == socketName` 判断。`TestListenControl` 加 `-race` 跑 5 次必须通过；5c-t 的就绪测试（启动 50 次）必须继续通过。
3. **iOS `exitCode ?? 0`**：退出码缺失时显示「退出码未知」，文案走本地化资源。
4. **`trust.remove(id:)`**（接口已由 Claude 定好，提交时 Claude 会把这段补进 P1-00，作为 Q50）：
   - Go 的 `conn.TrustEntry` 新增 `id string`，取值为 `hex(sha256(source + "\x00" + trustName + "\x00" + algorithm + "\x00" + publicKey))` 的前 16 位。文件内容不变时 ID 保持稳定，不能用行号或时间。
   - 新路由 `DELETE /v1/conn/trust/{id}`：删除 app 文件中的该条目，返回 204。条目来自 user 文件（`~/.ssh/known_hosts`）时返回 409 `trustReadOnly`；hashed 条目返回 409 `trustReadOnly`；ID 不存在时**不新增错误码**，返回 400 `invalidRequest`，message 写明「条目不存在」。
   - 同步更新 golden 契约（`conn/testdata/contract`），Go 和 Swift 两侧的契约测试都要通过。
   - Swift `TrustService` 新增 `remove(id:)`，并在 `AirTTYTrustEntry` 上加 `id`。macOS 和 iOS 的信任列表页都改为按 ID 删除。`reset(target:)` 保留，用于删除主机、修改目标时清理信任记录，两者用途不同。
   - 测试：已删除的服务器留下的孤儿条目能在列表中看到并删除；user 和 hashed 条目返回 409，界面上删除按钮置灰并附说明（遵循「不支持的项目置灰并说明，不隐藏」）。
5. **删除 `sshcore.DeployPublicKeyWithPool` 和 `DeployPublicKey`**：测试改为测试 `PreparePublicKeyDeployment` 加 `DeployOnClient`。
6. 第 6 行（MAS 本机终端）见 C 组。

## C · MAS 本机终端（用户裁定：App Store 版也必须能打开本机终端，只是权限不同）
**C1 根因**（必须先做，结论写进进度文件）
- MAS 版打开本机终端时返回 `operation not permitted`，Claude 查过 `log show`，没有看到沙盒拒绝记录。要定位具体是哪个系统调用、在哪一步失败：候选包括 `posix_openpt`、`grantpt`、`unlockpt`、`ptsname`、`open` 从设备、`setsid`、`TIOCSCTTY`、`fork`/`exec` `/bin/zsh`、登录 shell 解析（`resolveLoginShell` 读取 `/etc/passwd` 或 `getpwuid`）、`HOME` 环境变量、`execve` 参数中的 `-l`、`chdir`。
- 方法：在 MAS 构建里给 `mesh/ptyhost/process_unix.go` 的每一步临时加上带 errno 的诊断日志，或者用一个只在测试里用的 Go 测试二进制，以相同的 entitlement 签名后运行。用 `log stream --predicate 'sender == "Sandbox"'` 和 `sandbox-exec` 交叉验证。诊断代码在交付前删掉。
- 交付：失败的调用、errno、对应的沙盒操作名称，以及依据（日志原文）。
**C2 修复**
- 按根因修复，只走 `ptyhost` 这一条路径：不另写一条执行路径，不用临时例外 entitlement（`com.apple.security.temporary-exception.*`），不改系统配置。
- 修复后的行为：MAS 版能打开本机终端，执行 `ls`、`pwd`、`echo $HOME`、`uname -a`；默认工作目录是 App 容器内的 home；系统命令照常可用。用 App 测试或 XCUITest 证明，并截图。
- 如果查实根因是沙盒的硬限制（例如沙盒内完全不允许分配 pty），停下来写进「质询」，附上证据和可选方案，由 Claude 和用户裁定，不得自行降级为「置灰」或「隐藏入口」。
**C3 文件夹授权原型（只做原型，不接线）**
- 流程说明和 SwiftUI 原型放在 `docs/refactor/design/mas-local-terminal/`，原型代码放在 `App/macOS/Prototypes/`。
- 内容：
  - 首次打开本机终端时，说明 App Store 版的权限范围：能访问哪些位置，不能访问哪些；
  - 「授权文件夹…」入口，使用 `NSOpenPanel` 并保存 security-scoped bookmark；
  - 已授权文件夹的列表和撤销；
  - 访问未授权路径时，终端里应如何提示；
  - 直装版和 App Store 版在设置里的差异：不支持的项置灰并说明，不隐藏。
- 导出 PNG：macOS 浅色和深色 × 默认字号和大字号。apple-design 自查结果 Critical 和 High 必须为 0。阶段二由用户审批原型后再接线。

## 硬性要求
- Swift 文件不超过 500 行（豁免表只允许减少），Swift 6 严格并发，不新增依赖，不修改系统网络配置，不 commit，不修改 P1-00。
- 由事件驱动：不得轮询、用 `sleep` 等待、计数重试；不得用 `try?` 吞掉决定结局的错误。删除必须真正删掉，不得通过改名、包一层或挪到别的文件来绕过扫描。
- `scripts/check-unwired-hooks.sh` 必须通过。

## 验收（写进 `P1-05.progress.md` 的「5f 阶段一（Codex）」一节）
1. 删除清单：文件、符号、行数变化；仍然保留的每个符号及其理由。
2. B 组逐行结果；新增或修改的 Go 路由和契约 golden 变更。
3. C1 的根因证据；C2 的修复说明和截图；C3 原型的路径和自查结果。
4. 命令与结果：`TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR=$PWD/.build/p1-05ctr2/fixtures ./scripts/test-all.sh` 全绿；`cd mesh && go vet ./... && go test ./...`；B2 的 race 测试；§5f 全部 `git grep` 的输出。
5. 质询。
