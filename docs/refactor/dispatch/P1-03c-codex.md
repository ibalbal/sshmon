你是 Codex，执行 AirTTY 重构任务 P1-03 的 **3c：四种数据流 + 生命周期接线**。

## 先读（按顺序）
1. `AGENTS.md`（规则；本任务你负责 `mesh/**`）
2. `docs/refactor/cards/P1-00-interface.md`：契约。重点读 §7 #8、#10、#11，§8 Q1、Q5、Q9、Q10、Q16、Q17、Q20，§9 Q21，§10 Q30。冲突时以后面的裁定为准；§8 Q15 已被 §10 Q27 取代。
3. `mesh/conn/WIRE.md` §3：字节级帧格式（pty、exec、monitor、sftp）
4. `docs/refactor/cards/P1-03-arch.md` §4：connsvc 文件表（stream_*.go）
5. `docs/refactor/cards/P1-03.progress.md`：3a、3b 的结果和两轮审查。**末尾「留给 3c 的注意事项」必须遵守**
6. 现有实现：
   - `mesh/connsvc/*`（3b 已完成的骨架）
   - `mesh/netd/native_ssh_bridge.go`：旧 `/v1/ssh/bridge/*` 的 PTY、SFTP、monitor、exec 处理函数
   - `mesh/netd/control.go`：`handleBridgePTY`、`bridgeRelayPTYStreamWithHotMigration`（对端 PTY 中继与热迁移）
   - `mesh/netd/resumable_*.go`
   - `mesh/conn/lifecycle.go`：`SessionHooks`、`RegisterSession`、`MarkConnected`、`RunReconnect`、`ProbeSession`、`RunRTTRefresh`
   - `mesh/ptyhost`

## 目标
在 connsvc 中注册 `GET /v1/conn/stream/{kind}?ticket=`：消费 3b 的单次票据，升级为 101 双向流，按 **kind × engine** 分派；并把每个流接上 `conn.SessionLifecycle`（探活、断线重连、RTT 刷新）。完成后，`/v1/conn/*` 能独立承担 pty、exec、sftp、monitor 四种连接。

## 范围（只做这些）

### 1. 路由与分派 `http_stream.go`
- `GET /v1/conn/stream/{kind}?ticket=`：kind 必须与票据一致；票据无效、已用或过期时，按契约返回错误（升级之前用 JSON 错误，升级之后的错误经 SSE `state: failed` 上报，见 §8 Q10）。
- 分派：

| kind | 引擎 | 处理 |
| --- | --- | --- |
| pty | sshcore | `stream_pty.go` |
| pty | local | `stream_pty_hosted.go`，经 `Hooks.PTYHost`（ptyhost）创建或续连 |
| pty | netd（对端 PEER_PTY） | `stream_pty_peer.go`，经 `Hooks.OpenPeerStream` |
| exec / sftp / monitor | sshcore | `stream_exec.go` / `stream_sftp.go` / `stream_monitor.go` |
| monitor | netd（PEER_METRICS 分流，§8 Q1） | `stream_monitor.go` 经 `Hooks.OpenPeerStream` |
| 任意 kind | openssh | **3d 才实现**。本步在 ticket 阶段就返回 `opensshRequired`（与 3b 的运维路由一致），不注册任何占位处理 |

- 连接池 lane：pty 用 interactive，其他用 bulk（§8 Q20）。`interactive=false` 的票据不发 prompt，需要交互时直接以 `authRequired` / `hostKeyUnknown` 失败。

### 2. 帧格式（以 `WIRE.md` §3 和 golden 为准，不得自创）
- **pty**：先发 `{"type":"session",...}`（§9 Q21，golden `pty-session-control.json`），再发 `{"type":"route",...}`（golden `stream.pty.route.json`），然后是输出；输入支持 data、resize、ping、close、detach（type 9）。close 结束远端会话，detach 只断开附着。发起 PTY 时附带 env `COLORTERM=truecolor`（sshd 拒绝则忽略）。
- **exec**：先发类型 4 的 route 帧（golden `stream.exec.route.json`），再发 stdout、stderr、exit。
- **monitor**：沿用现有 `SM2\t` 行协议，先发 route 消息（golden `stream.monitor.route.json`）。
- **sftp**：裸字节流，不加帧；路由只通过 ticket 响应和 SSE 提供。
- 每个流开始时发一次 route，链路切换（重连成功、热迁移）时再发一次。

### 3. 生命周期接线（`stream_pty_reconnect.go` 等）
- 每个流建立成功后：`RegisterSession(sessionId, SessionHooks{Probe, Reconnect, OnNeedReconnect})`，`MarkConnected(sessionId, route)`，并启动 `RunRTTRefresh`。
- **sshcore 的 PTY 断线**：由 `RunReconnect` 按退避重连（1/2/4/8/16 s，之后每 16 s，§8 Q9）。成功后在**同一条流**里插入新的 route 帧，并重新建立 shell（`PersistentSessionMode` 不为空时重新接入持久化会话）。`exitCode == 0` 时不重连（§8 Q5）。
- **探活**（§8 Q16）：`keepalive@openssh.com`，5 s 超时，连续 2 次失败才进入 reconnecting；近 5 s 有输出时跳过。local、openssh 引擎的 `Probe` 为 nil。
- **对端 PTY（engine=netd）**：断开后按 `ResumeOffset` 重挂，属于**流内续连**（§10 Q30）：不经 Lifecycle 退避，也不发 `reconnecting`；超过 2 分钟仍未恢复时发 `state: failed`。
- 流结束时：`CloseSession(sessionId, exitCode)`，取消该会话的待答提示，并从会话表移除（复用 3b 的 `closeSession`）。`sessions/{id}/close` 必须能关掉正在运行的流。
- `cwd`：改为通过会话表找到该会话实际使用的池化连接。

### 4. 只留一份实现（必须做到）
- 旧 `native_ssh_bridge.go` 的 PTY、exec、SFTP、monitor 处理逻辑，以及 `control.go` 的对端 PTY 中继、热迁移逻辑，凡是与 Daemon 无关的部分都**搬**进 connsvc。旧的 `/v1/ssh/bridge/*`、`/v1/bridge/pty` 处理函数改为调用搬过去的实现。同一段逻辑只能有一份。
- 搬迁时如果需要 Daemon 内部能力，就在 `connsvc.Hooks` 里加字段，由 `netd/connsvc_hooks.go` 注入，不要让 connsvc 依赖 netd。
- 旧路由本身留到 3f 删除。

## 3b 审查得出的硬性要求
1. **新机制替换旧机制时，同一步里删掉旧的。** 3b 里新加了观察者机制，却留下了没人用的旧广播通道，被审查删除。本步如果新写的实现取代了某个旧函数、字段或通道，而旧的已经没有生产调用方，就在本步删除；只剩测试在用的，把测试迁到新接口。
2. **不加多余的锁。** 加锁之前先确认宿主或调用方是否已经串行化。不要在持锁时写盘、拨号、做网络读写。
3. **锁顺序**：`Service.mu → lifecycle → eventHub`。Lifecycle 的 hooks（Probe、Reconnect、OnNeedReconnect）**不得在持有 lifecycle 锁时**调用会获取 `Service.mu` 的方法。在 `RunReconnect` 中调用 Reconnect hook 时，确认 lifecycle 锁已经释放。
4. 私有函数不加项目前缀；`xxxLocked` 表示调用方全程持锁，函数内部若释放锁，名字要写明（如 `...AndUnlock`）。

## 测试
- 契约：`stream.request.json`、`stream.{pty,exec,monitor}.route.json`、`pty-session-control.json` 都要通过真实 handler 读出，并按契约类型严格解码。
- 用 sshcore 已有的测试 SSH 服务器（参考 `netd/*_test.go`、`sshcore/*_test.go` 中的现有做法），对每种 kind 做端到端测试：pty 的 session → route → 输出顺序、resize、detach 与 close 的区别；exec 的 route → stdout → exit；sftp 的读写；monitor 的 route 加 SM2 行。
- 重连：断开 SSH 后同一条流出现新的 route 帧，SSE 依次出现 reconnecting → connected；`exitCode == 0` 时不重连；auth 和 hostIdentity 类错误不重试。
- 对端 PTY：流内续连成功时不发 reconnecting；超过窗口时发 failed（可以缩短窗口做测试，但生产值必须是 2 分钟）。
- `sessions/{id}/close` 关闭正在运行的流；票据重复使用、kind 不匹配、过期都按契约报错。
- 已有测试的断言不改（因删除旧接口而迁移的测试除外，并在结果中说明）。

## 规则
- 非测试文件 ≤500 行，函数 ≤80 行；`./scripts/check-go-file-size.sh` 必须通过。若有存量文件变短，按门禁提示同步降低 allowlist 中的数值。
- **不引入新的第三方依赖**（go.mod 不变）。确实需要新库、新协议或新 IPC 时，停下来写进结果，由用户确认。
- 不改契约（golden、`conn/wire.go`、`WIRE.md`）。发现契约有问题，写进结果，不要自行修改。
- 不碰 `App/**`、`Packages/**`；不修改系统网络配置；不上传；不 commit、不 push、不建分支。
- 范围外的问题写进 `docs/refactor/BACKLOG.md`。

## 环境（在 `mesh/` 下）
```sh
export GOSUMDB=off GOTOOLCHAIN=local GOFLAGS=-mod=mod GOPATH=$PWD/../.build/gopath GOMODCACHE=$PWD/../.build/gopath/pkg/mod GOCACHE=$PWD/../.build/gocache GOPROXY=off
```
netd、mobile 和端到端测试要绑定本机端口；在沙箱内被拒绝时，到沙箱外跑。

## 验收（全部通过，输出摘要写进结果）
```sh
cd mesh
gofmt -l conn connsvc frame ptyhost internal netd mobile sshcore     # 无输出
go vet ./... && GOOS=windows go vet ./connsvc ./ptyhost ./netd ./internal/... && GOOS=linux go vet ./connsvc ./netd
go test -race -count=1 ./conn/... ./connsvc/... ./sshcore/... ./ptyhost/... ./netd/... ./mobile/...
go test -race -count=5 ./connsvc/...        # 流与重连测试不得抖动
cd .. && ./scripts/check-go-file-size.sh && ./scripts/check-unwired-hooks.sh
```
已知且与本任务无关：`GOOS=windows go vet ./mobile` 失败；`server/relay.go`、`server/udp_relay.go` 未经 gofmt；`TestCrossAccountGrantTicketAndInstantRevocation` 偶发失败（见 BACKLOG）。

## 交付
在 `docs/refactor/cards/P1-03.progress.md` 末尾追加「3c（Codex）」一节，包括：
- 新增和修改的文件（每个文件的行数与职责）
- 从 `native_ssh_bridge.go`、`control.go` 搬出的逻辑，以及旧处理函数改为调用哪里
- 本步删除的旧符号（依据硬性要求第 1 条）
- 锁顺序说明：新增了哪些锁，与 `Service.mu → lifecycle → eventHub` 的关系
- 测试命令与输出摘要
- 留给 3d 的事项
- 未完成项

race 测试日志写到 `docs/refactor/phase-1-evidence/p1-03c-race.log`。
