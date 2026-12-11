你是 Codex，执行 AirTTY 重构任务 **P1-05 5e 阶段二：认证提示与拒绝界面接线**。

阶段一的原型已经由 Claude 审查、用户批准（提交 `2273d8b`、`1ef9850`、`f469d26`）。本阶段把原型接上真实数据，成为正式实现，**不重写**。

**执行方说明**
- 本阶段获准修改 `App/macOS/**`、`App/iOS/**`、`App/Shared/**`、`App/Tests/**`、`Packages/SSHMonKit/**`、`SSHMon.xcodeproj/project.pbxproj`、本地化资源，以及 `mesh/**` 下的**测试文件**（只用于第 C2 项）。
- 不得修改 `mesh/**` 的非测试代码、`Packages/SwiftTerm/**`、P1-00。如果 Go 侧行为与契约不符（例如同一主机同时出现两个提示），停下来写进「质询」，不要自行修改 Go 实现。
- HEAD 为 `f469d26`，工作区干净。不要 commit。
- 设计遵循 `.claude/skills/apple-design/SKILL.md` 和 PLAN §5.2。

## 先读
1. `docs/refactor/design/conn-prompts/FLOW.md`，以及各场景的 PNG。
2. `docs/refactor/cards/P1-05.progress.md` 的「5e 阶段一（Codex）」和「Claude 审查 5e 阶段一」。
3. `docs/refactor/cards/P1-00-interface.md`：§8 Q3、Q12、Q20（凭据保存）；§10 Q36、Q40、Q41、Q44、Q46、Q47。
4. `docs/refactor/BACKLOG.md` 中目标为「P1-05 5e」的两行。完成后标为 ✅，并写明由本阶段完成。

## 用户裁定（2026-12-11）
1. **队列顺序：用户刚发起的前台请求优先。** 后台请求排在所有前台请求之后；同一类请求之间按到达顺序排列。
2. **iPhone 下滑关闭 = 稍后处理，不取消。** 下滑后提示保留在队列里，「需要你」标记仍在，发起该请求的页面（例如终端）显示「等待认证 · 点按继续」，点按后重新打开。只有点「取消」，才发送 `accepted: false, reason: .cancelled`。

## A · 阶段一审查要求的修改
1. **指纹变化页**：「取消」作为主按钮（安全的默认选项），「核对并准备替换…」改为普通按钮。二次确认页保持「最后一步没有回车默认动作」。
2. **去掉 `AirTTYPromptPresenter` 的按主机去重（`HostIdentity`）。** 所有提示都要显示出来，不能藏起来。「同一主机只认证一次」由 Go 侧保证（见 C2），客户端不掩盖违约。相应的测试改为：同一主机的终端、SFTP、Fleet 同时打开时，事件流里本来就只有一个提示。
3. **重连横幅**：不再显示字节数，改为「已排队的输入，续上后发送」。字节数只保留在无障碍描述或诊断信息中。
4. 按上面的两项裁定，调整排队逻辑和 iPhone 的 sheet 行为，补确定性测试：前台请求插到后台请求之前；下滑后提示仍在队列中；点「取消」后才出队。

## B · 接线（三端：macOS 直装、MAS、iOS）
1. **一个展示模型，三端共用。** 每个 App 进程只有一个 `AirTTYPromptPresenter` 实例，订阅 `ConnectionEventStore.updates()`。macOS 的工作台、iOS 的各页面只渲染它的输出，回答统一通过 `ConnectionClient.respond(promptID:_:)` 发出。不得在各个功能里各写一份提示处理逻辑。
2. **请求来源（前台还是后台）只在一处记录。** 各功能发起连接时，把 `sessionID → 来源` 登记到同一个地方（放在 `SSHMonCore`，与 presenter 相邻），presenter 从那里读取。用户点击触发的连接（打开终端、打开 SFTP、点「测试连接」、点转发）算前台；Fleet 的自动采集、自动续接、启动时恢复会话算后台。请说明你的实现和每个调用点的归类。
3. **删除 5d 的过渡开关**（BACKLOG）：删除 `ConnectionClient(allowsInteractiveAuthentication:)` 和 `AirTTYTerminalAttachment(interactive:)`，所有入口都按交互请求。删除后，P1-00 §10 Q46 里「`interactive` 仅为过渡」那一句由 Claude 更新，你在结果里提醒即可。
4. **记住密码**：按 Q20 的语义处理，只有在主机确认登录成功后才写入钥匙串。取消或失败时清除草稿。设备不能使用钥匙串时，开关置灰并说明原因（模拟器返回 `-34018` 属于这种情况，要能正确显示）。
5. **拒绝与重连**：五类拒绝在开流时显示弹窗，途中被拒在终端、SFTP、Fleet 中显示横幅；重连状态、「断线期间输入的内容未发送」提示，都接上真实事件（Q36、Q40、Q41、Q44）。来源是 `AirTTYConnError.reason`、附着组件的事件，以及各流的终态，不得解析错误字符串。
6. **错误文案改用本地化资源**（BACKLOG）：`AirTTYConnError.errorDescription` 中写死的中英文案，和「中文 key 没翻译就退回英文」的分支都删除，改为使用包内的本地化资源。阶段一 `FLOW.md` 里的中英文案也全部进入本地化资源。

## C · 验证
1. **端到端：每台主机只认证一次。** 用一个要求「未知指纹 + 密码」的回环 SSH 夹具，在同一台主机上同时打开终端、SFTP 和 Fleet。断言：只弹出一次指纹确认、一次密码输入；回答之后三个功能都连上。macOS 直装版跑真实 netd；iOS 在模拟器上跑。
2. **Go 测试（只加测试）**：证明同一主机的并发请求只产生一个提示（跳板机的各跳除外，它们本来就是不同的身份）。如果测试失败，说明 Go 违约，写进「质询」，不要改 Go 实现。
3. 包测试覆盖 presenter 的全部规则：前台优先、下滑稍后处理、快照替换后自动关闭、新 epoch 清除旧提示。
4. **真实 App 截图**：每个场景至少一张浅色默认字号的截图（macOS 和 iPhone），与原型 PNG 并排放进 `docs/refactor/phase-1-evidence/p1-05e-*`，然后再做一次 apple-design 自查，Critical 和 High 必须为 0。

## 硬性要求
- Swift 文件不超过 500 行，Swift 6 严格并发，iOS 最低版本 17，不新增第三方依赖，不修改系统网络配置，不 commit，不修改 P1-00。
- 由事件驱动：不得轮询、用 `Task.sleep` 等待某件事、计数重试，也不得使用一次性标志或返回默认值的扩展；不得用 `try?` 吞掉决定结局的错误。不得通过换个写法、改名或包一层来绕过下面的扫描。
- 扫描（在 `App/` 和 `Packages/` 下必须零命中）：
  ```
  rg -n 'allowsInteractiveAuthentication|HostIdentity' App Packages
  rg -n 'interactive: Bool = true' Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment.swift
  ```

## 验收（写进 `docs/refactor/cards/P1-05.progress.md` 的「5e 阶段二（Codex）」一节）
1. 改动和删除的文件与符号。
2. presenter 的接线路径，以及每个调用点的来源归类（前台还是后台）。
3. 命令与结果：Swift 包全量；macOS 直装全量；iOS 构建；MAS 构建；`./scripts/test-all.sh` 全绿；`cd mesh && go vet ./... && go test ./...`；上面两条扫描的输出。
4. C1 的端到端证据（日志加截图或录屏），以及 C4 的截图对照。
5. 「质询」。

## 补充授权（2026-12-11，用户批准）· 回应 Q20 质询

**裁定**：契约 Q20 不改，问题在 Go 一侧：两条运维路径行为不一致。OpenSSH 运维路径认证成功后会调用 `MarkConnected`（`remote_process_maintenance.go`）；内置 SSH 路径的 `/test`、`/deploy-key`、`/forwards/sync` 不会。

**D1 · Go 修改（本卡唯一允许修改的 Go 生产代码）**
- 允许修改 `mesh/connsvc/maintenance.go`、`mesh/connsvc/maintenance_forwards.go`，以及与它们直接相关的 `mesh/connsvc` 文件；改动的文件逐一列在结果里。
- 内置 SSH 的这三个运维入口认证成功后，用调用方传入的 `sessionID` 发布 `state=connected`。认证失败或被取消时不发。
- **两条路径共用同一个「认证成功 → 标记已连接」的实现**：从 OpenSSH 路径中提取一个公共函数，两边都调用它，不得复制代码。如果内置 SSH 路径需要为阻塞 RPC 的 `sessionID` 登记会话条目，就和 OpenSSH 路径用同一套登记与清理方式，RPC 结束后清理干净，不留下僵尸会话。
- 测试：把临时 overlay 测试 `TestSSHCoreMaintenanceQ20Observation` 改成正式测试。断言三个入口在「未知指纹 + 密码」场景下各发一次 `connected`；认证失败或取消时不发；RPC 结束后会话被清理。用 `-race` 连续跑 20 次。

**Swift 侧**：「记住密码」统一以该 `sessionID` 的 `state=connected` 作为唯一保存时机，三类运维操作也一样，不得按各个 RPC 的返回字段分别判断。

D1 完成后，继续执行 A、B、C 全部内容，验收要求不变。
