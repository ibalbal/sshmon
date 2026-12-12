你是 Codex，执行 AirTTY 重构任务 **P2-01：netd 托管全部 PTY（本机、OpenSSH、SSHCore）+ `pty-sessions` 列表与续接**。

**执行方说明**
- HEAD 为本卡的派发提交。工作区里另有 P2-02a、P2-03 两张卡在**同时**执行，文件集互不重叠。不要 commit。
- 允许修改：
  - `mesh/ptyhost/**`、`mesh/connsvc/**`、`mesh/conn/**`（wire 类型、golden、`WIRE.md`）、`mesh/proto/**`（只限 PTY 相关类型）；
  - `mesh/netd/` 中与 PTY 相关的文件（`agent_local_pty_control.go`、`connsvc_local_pty.go`、`pty_*`、`agent_broker_control.go` 中的路由注册行）；
  - `mesh/cmd/airtty/`（只限 `term list` 迁移）；
  - `Packages/SSHMonKit/Sources/SSHMonCore/Connection/**`、`Packages/SSHMonKit/Sources/SSHMonCore/Testing/FakeConnectionService.swift`、`Packages/SSHMonKit/Tests/SSHMonCoreTests/` 中连接相关的测试；
  - `App/**`：**只限**因 `AirTTYTerminalEvent` 新增 `shellReplaced` 而必须补上的 switch 分支（机械修改，逐个列在结果里）；
  - `docs/refactor/cards/P2-01.progress.md`、`P2-01.result.md`、`docs/refactor/phase-2-evidence/p2-01-*`。
- **不得修改**：`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**`（P2-02a 在改）、`Packages/SwiftTerm/**`（P2-03 在改）、`docs/refactor/cards/P2-00-interface.md`（契约只由 Claude 改）。契约有疑问时写进 progress 文件的「质询」一节，按你认为最合理的方式继续，不要停下等待。
- 构建目录统一放在 `.build/p2-01*`。另外两张卡也在编译 SSHMonKit：如果编译错误出自你不负责的目录，不要动手修，记进 progress 文件，稍后重跑。
- Go 部分（A～E）与 Swift 部分（F）的文件集不重叠。先完成 E 的 golden，再把 F 交给子代理并行。

## 先读
1. `docs/refactor/cards/P2-00-interface.md`，尤其是 §0（裁定 T2、U1、U4）、§2、§6.3、§8 全部、§11。
2. `docs/refactor/cards/P1-00-interface.md` 的 Q17、Q21、Q40、Q41、Q42、Q44、Q46，以及 3g 节（PTY 控制帧）。
3. `mesh/conn/WIRE.md` §3.4（PTY 帧）。
4. 现有代码：`mesh/ptyhost/`、`mesh/connsvc/stream_pty*.go`、`mesh/connsvc/http_stream.go` 的 `streamHandler`、`mesh/netd/agent_local_pty_control.go`、`Packages/SSHMonKit/Sources/SSHMonCore/Connection/AirTTYTerminalAttachment.swift`、`AirTTYClientPTY.swift`。

## A · SSHCore PTY 也由 `ptyhost` 托管（契约 §8.3，裁定 T2）
1. 为 SSHCore 实现 `ptyhost.Handle`：
   - 负责 channel 读写、window-change、退出码。
   - `Wait()` 只在远端 shell 真正退出、或会话被关闭时返回。
2. **把 SSHCore 的流内重连搬进这个 Handle**（现在在 `stream_pty_reconnect.go`）。规则沿用 P1-00 Q42 与 §8 Q9：
   - 退避 1/2/4/8/16 s，之后每 16 s 一直重试，不加抖动；
   - sleep 期间暂停，wake 和 networkChanged 时立即尝试；
   - `reconnectNow(sessionId)` 直接作用到这个 Handle；
   - 认证错误与主机身份错误不重试。
3. **没有客户端附着时照样重连**（App 已退出）：
   - 重连需要交互（口令、主机密钥确认）而当前没有附着方时，Handle 停在「等待附着」状态，不把会话判为失败。
   - 下一次有客户端附着时，再按 P1 的 PromptBroker 发出提示。
   - 在 progress 中写清楚这一状态怎样对外体现（SSE 的 `state` 与 `error.code`）。
4. 换成新 shell 时，`ptyhost` 向所有附着方发控制帧 `{"type":"shellReplaced"}`。字节偏移继续累计，不归零。
5. 附着期间，状态事件（connecting / reconnecting / connected）照旧按附着流的 `sessionId` 经 SSE 发布；新的附着建立时，先重放当前状态。
6. `streamHandler` 的 PTY 分支统一为 `streamHostedPTY`（本机、OpenSSH、SSHCore 三种）。对端 `Engine=netd` 不在此列，它本来就由对端托管。
7. 删除 `sshPTYBridge` 及其方法、detach 等同 close 的分支，以及因此不再使用的函数。`git grep -w sshPTYBridge` 为 0。
8. 远端持久化（`PersistentSessionMode`，tmux/screen）照常工作：命令仍由 sshcore 构造，托管不改变它的行为。
9. `ptyhost.Handle` 不得依赖具体引擎；环形缓冲和偏移计数只在 `ptyhost` 里实现。P3-03 的远端托管程序会作为另一种 Handle 接入（契约 U4）。

## B · 会话寿命、可见性、命名（契约 §8.2，用户 2026-12-12 裁定）
1. **一条规则**：会话活到有人结束它，或者它依赖的共享结束为止。**删除** detach 后 12 h 回收的计时器（`defaultPTYDetachedTTL` 及相关代码）。
2. 共享会话（`opener.kind=share`）在共享**到期**或**被撤销**时立即结束。
   - 撤销已有 `RevokeByGrantOrShare`。
   - 到期目前只会切断流，不结束会话，要补上。用已有的到期时间驱动定时结束，不得轮询。
3. 可见性与权限按契约 §8.2 的表实现：
   - 主人能看到这台 Mac 上的全部会话（含共享会话），能重命名、能结束；
   - 共享持有者只能看到、操作同一份共享下的会话；
   - 主人默认**不能附着**共享会话。

   改动集中在 `ptyhost` 的授权判断（`AuthorizeCaller` 一带），把「能看、能改名或结束、能附着」拆成三个明确的判断，各自有决策表测试。
4. 数量：全局 64 个（现值）；每份共享最多 8 个。超出返回 `maxSessions`。已退出的会话沿用 5 分钟回收。
5. **命名**：
   - ticket 的 `pty.name` 给出基础名；省略时，远端用目标主机名，本机用设备名。
   - netd 为同名的存活会话依次编号（「prod-db」「prod-db 2」），取最小的未用编号。
   - `PATCH` 重命名：1～64 个字符；空字符串表示恢复默认名；手动起的名字允许重复。
   - 名字与 `nameIsDefault` 都存放在会话上（不放进 `labels`）。
6. `PTYSessionInfo` 按契约补齐 `opener`、`attachments`、`lastActivityAt`、`name`、`nameIsDefault`。
7. 普通 shell 的回放缓冲默认由 256 KiB 提高到 1 MiB；上限 4 MiB、全局预算 128 MiB 不变。

## C · ticket 与控制帧（契约 §8.1）
1. `pty.labels`：只在新建会话时生效，限制沿用 `ptyhost` 现值（32 个、键 64 字节、值 256 字节）。超出返回 `invalidRequest`，不得静默截断。
2. `session` 控制帧增加 `replayFrom`。`resumeOffset` 小于缓冲起点时，从起点回放，`replayFrom` 取实际起点。
3. 带回放的续接完成后，让全屏程序重画一次：本机与 OpenSSH 向前台进程组发 SIGWINCH，SSHCore 发一次 window-change。在测试中断言确实发出，且每次续接只发一次。

## D · 路由（契约 §8.2）
1. 新增 `GET /v1/conn/pty-sessions?peerNodeId=`、`PATCH /v1/conn/pty-sessions/{ptySessionId}?peerNodeId=`（重命名）、`DELETE /v1/conn/pty-sessions/{ptySessionId}?peerNodeId=`，返回契约中的 `PTYSessionInfo`。
   - `peerNodeId` 非空时，经 `PEER_PTY_CTRL` 向对端执行同样的操作，可见范围由对端按 B.3 判定。授权拒绝映射为 `policyDenied` 加 `denyReason`（P1 Q36）。
2. 删除 `/v1/agent/local-pty` 的 **GET 与 DELETE**（POST 保留，留给阶段 3）。
   - 调用方 `mesh/cmd/airtty` 的 `term list` 迁到新路由，原来按 `workspaceId` 过滤改为读 label `airtty.workspaceId`。
3. SSE 事件：本机会话新建、改名、附着变化、退出、结束时，在 `/v1/conn/events` 发送 `ptySession`（完整的 `PTYSessionInfo`）与 `ptySessionRemoved`（`{ptySessionId}`），纳入现有的游标与快照机制（P1 Q38）。
4. cbridge（iOS/MAS）经 `SMConn_Connect` 访问同一个 connsvc handler，新路由自动可用。在 progress 中确认这一点，并说明 iOS 本机列表为空、`local` 返回 `policyDenied` 的行为（契约 T5）。

## E · 契约 golden 与 WIRE.md（契约 §8.4）
1. 在 `mesh/conn/testdata/contract/p2/` 下按契约 §8.4 生成全部 golden：
   - `ticket.pty.labels.request.json`
   - `pty-sessions.list.response.json`、`pty-sessions.list.peer.response.json`（样例要覆盖三种 `opener.kind`）
   - `pty-sessions.patch.request.json`、`pty-sessions.patch.response.json`
   - `pty-sessions.delete.error.json`
   - `events.ptySession.json`、`events.ptySessionRemoved.json`
   - `pty.control.session.replay.json`
   - `pty.control.shellReplaced.json`
2. Go 契约测试覆盖全部 golden。
3. `WIRE.md` 增加路由表行和控制帧说明。

## F · Swift 连接层（只在 `SSHMonCore/Connection` 与 `Testing`）
1. `ConnectionService` 增加 `var ptySessions: any PTYSessionService { get }`：
   - `list(peerNodeID:)`、`rename(ptySessionID:name:peerNodeID:)`、`terminate(ptySessionID:peerNodeID:)`；
   - SSE 的 `ptySession` / `ptySessionRemoved` 并入 `ConnectionEventState.ptySessions`（P1 Q39 单一状态源）；
   - DTO 为 `AirTTYPTYSessionInfo`；
   - `ConnectionClient` 实现，`FakeConnectionService` 同步提供。
2. `AirTTYTerminalAttachment` 的构造参数增加 `name`、`labels` 与 `resume`，透传到 ticket。
3. `AirTTYTerminalAttachedInfo` 增加 `replayFrom`；客户端的 resumeOffset 从 `replayFrom` 开始累计（修订 Q21 的起点规则）。
4. `AirTTYTerminalEvent` 增加 `case shellReplaced`；App 中受影响的 switch 只做机械补充，保持现有行为，并逐个列出。
5. `ConnectionContractTests` 解码同一批 p2 golden。

## G · 测试（Go 为主）
1. **迁移 `testForkPTYAcquiresControllingTTYDeliversCtrlCSigintAndReapsWithoutZombie` 的语义到 Go**（`ptyhost` 或 `netd`）：
   - 子进程拿到控制终端；
   - Ctrl-C → SIGINT → 退出码 130；
   - 子进程被回收，无僵尸进程。

   现有测试已覆盖的部分，列出测试名即可，不要重复写。Swift 中的原测试由 P2-05 删除，本卡不动。
2. SSHCore 托管（用仓库现有的测试 sshd 夹具）：
   - detach 后续接，输出按偏移连续，无重复、无丢失；
   - 没有附着方时断线，后台重连，换成新 shell 时广播 `shellReplaced`；
   - 没有附着方时需要交互，进入「等待附着」，附着后发出提示；
   - `close` 会结束远端 shell。
3. 列表、重命名、结束：本机、对端、授权拒绝；`labels` 原样返回；已退出的会话带退出码；SSE 事件按变化发出，且只发一次。
4. 寿命：任何会话 detach 后都不会被计时回收（用注入的时钟验证，不要 sleep）；共享到期和被撤销时，其会话立即结束。
5. 可见性与权限决策表：主人、同账号设备、共享持有者、另一份共享的持有者，分别对三种 `opener.kind` 做看、改名、结束、附着四种操作，逐格断言。
6. 命名：默认名编号取最小未用编号；会话结束后编号可以复用；手动重名不加编号；空名恢复默认；超长名返回 `invalidRequest`；每份共享 8 个的上限。
7. `replayFrom` 有缺口的场景；续接后 SIGWINCH 与 window-change 各发一次。

## 硬性要求
- 由事件驱动：不得轮询，不得用 `sleep` 等待，不得计数重试。不得用 `_ =` 或 `try?` 吞掉决定结局的错误。
- Go 文件的行数豁免只能减少，不得增加；Swift 文件不超过 500 行；Swift 6 严格并发。
- 不新增依赖，不修改系统网络配置，不 commit。

## 验收（写进 `docs/refactor/cards/P2-01.result.md`，过程记录写在 `P2-01.progress.md`）
1. 做了什么、删了什么：删除的符号逐个列出，附 `git grep -w` 结果。
2. 测试命令与输出摘要：
   - `cd mesh && go vet ./... && go test ./...`
   - `cd mesh && go test -race ./ptyhost/... ./connsvc/... ./netd/...`（在沙箱外运行）
   - `swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-01-spm`
   - `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR=$PWD/.build/p1-05ctr2/fixtures ./scripts/test-all.sh`（因为改了 App 中的 switch）
3. 证据：在 `docs/refactor/phase-2-evidence/` 下放一份真实演示的日志，场景为本机 netd + 测试 sshd：SSHCore 会话 → detach → 杀掉客户端进程 → 列出会话 → 按偏移续接，输出连续。
4. 「等待附着」状态的对外表现说明；可见性与权限决策表。
5. 质询与未完成项。
