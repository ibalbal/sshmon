# P1-03 前置 · Go 侧架构设计（作者：Claude；状态：**已批准（2026-12-08）**；T2、T6 写入 P1-00 §10）

起因：用户审查指出 `netd/pty_sessions.go` 一个文件 2685 行。P1-03 要在 PTY 会话管理上挂 OpenSSH 回退托管，又要新增整套 `/v1/conn/*`，如果继续往大文件里加，阶段 1 结束时 netd 会更难维护。本卡先定 Go 侧的分包与分文件规则，P1-03 按本卡落地。

## 1. 规则（阶段 1 起对所有新代码和被改动的 Go 文件生效）

| 项 | 规则 |
| --- | --- |
| 文件 | 单一职责；目标 ≤ 400 行，硬上限 500 行（不含测试）。 |
| 函数 | ≤ 80 行；超过就按步骤拆成具名小函数。 |
| 包 | 按领域分包，不按「netd 什么都放」。依赖只能单向：`proto` ← `frame` ← `conn` ← `ptyhost` / `connsvc` ← `netd` / `mobile`。下层不得 import 上层。 |
| 存量大文件 | 不追加新职责；哪张卡改到它，哪张卡负责把被改动的那部分拆出去（见第 5 节排期）。 |
| 门禁 | 新增 `scripts/check-go-file-size.sh`：本阶段新建或改动的非测试 Go 文件超过 500 行即失败（存量文件列入 allowlist，只减不增）。 |

## 2. 新包 `mesh/frame`：线路编解码（从 `netd/streams.go` 搬出）

`netd/streams.go`（814 行）里前 260 行是纯编解码，后半是 QUIC 入站处理，两件事混在一起。

| 文件 | 职责 | 来源 |
| --- | --- | --- |
| `frame/pty.go` | `Writer`（WriteData/Resize/Exit/Close/Ping/Pong/Control/Detach）、`Read` / `ReadInto`、1 MiB 上限 | `streams.go:98-246` |
| `frame/jsonline.go` | `WriteJSONLine` / `ReadJSONLine` | `streams.go:62-97` |

netd、ptyhost、connsvc 都只用 `frame`。`streams.go` 剩下 QUIC 入站部分，改名 `netd/inbound_streams.go`。

## 3. 新包 `mesh/ptyhost`：PTY 会话宿主（从 `netd/pty_sessions.go` 搬出）

原 `pty_sessions.go` 第 1–2483 行已迁入 `ptyhost`；第 2484 行起的入站处理现位于 `netd/pty_inbound.go`。

| 文件（相对于 `mesh/`） | 职责 |
| --- | --- |
| `ptyhost/host.go` | `Host`、`NewHost(opts...)`、`WithStarter`、`WithRingCapacity`、`WithGrantRingBudget`、查询、关闭、撤销 |
| `ptyhost/create.go` | `GetOrCreate` 依次处理规范化、复用、校验、预留、启动和发布 |
| `ptyhost/budget.go` | 环形缓冲预算、`reservation`、`checkBudgetLocked`、`addPendingLocked` / `releasePendingLocked` |
| `ptyhost/caller.go` | `Caller`、`AuthorizeCaller` |
| `ptyhost/launch.go` / `ptyhost/env.go` | `LaunchSpec` 校验、会话 ID、`SanitizeTerm`、环境变量清洗 |
| `ptyhost/handle.go` / `ptyhost/process_unix.go` / `ptyhost/process_windows.go` | `Handle`、`Start`、`StartWithSpec` |
| `ptyhost/session.go` / `ptyhost/ring.go` | `Session`、读循环、回放环 |
| `ptyhost/attach.go` / `ptyhost/attach_leg.go` / `ptyhost/attach_input.go` | 附着开启（加锁区）、握手、收发；换腿、角色、游标；输入帧分发 |
| `ptyhost/arbitration.go` / `ptyhost/ctrl.go` / `ptyhost/pump.go` / `ptyhost/detach.go` | 控制权仲裁、ctrl 请求、输出泵、分离 |
| `ptyhost/stream.go` | `AbortableStream` 接口，由 netd 的 `BufferedStream` 实现 |
| `ptyhost/testhooks.go` | `InjectForTest`，供 netd 跨包测试构造会话 |
| `internal/testkit/` | ptyhost 与 netd 共用的测试替身，包括 FakePTYHandle、管道、本地 PTY 和 shell 命令 |
| `internal/winshell/` | Windows shell 选择，作为叶子包避免循环依赖 |
| `netd/pty_inbound.go` | 入站调用方身份解析、`servePersistentInboundPTY`、`serveInboundPTYCtrl` |

**规则**：这一步是**纯搬迁加拆函数**，不改行为。现有 PTY 测试（`pty_sessions_test.go`、`pty_sessions_multi_test.go`、`pty_transport_fixes_test.go`、`pty_winch_unix_test.go`、`pty_windows_test.go`）随之迁入 `ptyhost`，断言一行不改，`-race` 全绿才能进入下一步。netd 改为持有 `*ptyhost.Host`，删除 `ptySessionManager` / `managedPTYSession` 名字。

## 4. 新包 `mesh/connsvc`：连接服务（P1-03 主体）

现在 `/v1/ssh/*` 的处理函数是 `Daemon` 的方法，散在 `native_ssh.go`（869 行）与 `native_ssh_bridge.go`（1035 行）里；iOS 的 `mobile/manager.go`（2412 行）又有一套自己的连接池、提示代理和规划器。P1-03 用一个**不依赖 `Daemon`** 的服务替代两者：macOS 的 netd 和 iOS 的 cbridge 挂同一个 `connsvc.Service`，满足 P1-00 §8 Q15「cbridge 镜像 HTTP，不另起语义」。

```go
// connsvc.Hooks 由宿主注入；iOS 没有登录 Mesh 时，Mesh 相关字段为 nil。
type Hooks struct {
    StateDir          string
    Caps              conn.PlatformCaps
    SelfNodeID        func() string
    PeerLookup        func(peerID string) (conn.PeerRouteState, bool)
    DialPeerSubnet    func(ctx context.Context, peerID, addr string) (net.Conn, error)
    DialPeerHostSSH   func(ctx context.Context, peerID string) (net.Conn, error)
    OpenPeerStream    func(ctx context.Context, peerID string, req proto.StreamOpenRequest) (io.ReadWriteCloser, proto.StreamOpenResponse, error) // Engine=netd
    Preferences       func() conn.Preferences
    UpdatePreferences func(ctx context.Context, p conn.Preferences) (conn.Preferences, error)
    PTYHost           *ptyhost.Host // 本机 PTY 与 OpenSSH 回退；iOS 为 nil
    Executable        string        // netd 自身路径：ProxyCommand direct-dial 与 askpass
    ControlSocket     string
}
```

| 文件 | 职责 |
| --- | --- |
| `connsvc/service.go` | `Service` 组装：pool、forwards、Broker、TrustStore、Planner、Lifecycle；`New`、`Close`；`Register(mux)` |
| `connsvc/sessions.go` | 会话表：sessionId → kind、target、plan、当前路由、关闭函数、所用池连接 |
| `connsvc/tickets.go` | 单次票据：签发、消费、过期 |
| `connsvc/events.go` | SSE 中心：合并 prompt / promptClosed / route / state，单调 id，256 条环形补发，首连快照 |
| `connsvc/http_util.go` | 解码（拒绝未知字段）、`APIError` 映射与状态码 |
| `connsvc/http_plan_ticket.go` | `plan`、`ticket` |
| `connsvc/http_stream.go` | `GET stream/{kind}`：升级、按 kind × engine 分派 |
| `connsvc/http_events.go` | `GET events`（SSE 写出、`Last-Event-ID`） |
| `connsvc/http_trust_prompts.go` | `trust` 三个方法、`prompts/{id}` |
| `connsvc/http_env_prefs.go` | `environment`、`preferences` |
| `connsvc/http_sessions.go` | `sessions/{id}/close`、`reconnect`、`servers/{id}/evict`、`cwd` |
| `connsvc/http_maint.go` | `test`、`keygen`、`deploy-key`、`agents`、`forwards/{status,sync}` |
| `connsvc/stream_pty.go` | sshcore PTY：首帧 session + route；输出、输入、resize、ping、close、detach |
| `connsvc/stream_pty_reconnect.go` | 接 `Lifecycle`：探活、断线后按退避重连并在**同一条流**里插入新的 route 帧 |
| `connsvc/stream_pty_hosted.go` | `local` 与 `openssh` 引擎：经 `ptyhost` 创建 / 续连，转成同一种流 |
| `connsvc/stream_pty_peer.go` | `netd` 引擎（对端 PEER_PTY） |
| `connsvc/stream_exec.go`、`stream_sftp.go`、`stream_monitor.go` | 三种流 |
| `connsvc/openssh/argv.go` | 组 `ssh` 参数：`ControlPath` / `ControlMaster=auto` / `ControlPersist=600`、`UserKnownHostsFile`、`ProxyCommand=<netd> direct-dial %h %p` |
| `connsvc/openssh/askpass.go` | askpass 客户端（netd 以 askpass 模式被 ssh 调起，回连控制 socket）与服务端（转成 `Broker.Ask`） |

**askpass 的偏差说明**：卡里写的 `SSHMonAskpass` 在仓库里已经没有源码（只剩 Swift 的路径引用）。改为由 netd 自身充当：`SSH_ASKPASS=<netd 路径>`、`SSH_ASKPASS_REQUIRE=force`，再用环境变量 `AIRTTY_ASKPASS_TOKEN` 标识会话；netd 启动时看到这个变量就进入 askpass 模式。它通过控制 socket 的内部路由 `POST /v1/conn/internal/askpass` 回连，这条路由不对 Swift 开放，不进 golden。

**netd 侧收尾**：`native_ssh.go`、`native_ssh_bridge.go` 整体删除（删除放在单独提交，与 P1-05 一起合并）。CLI 子命令 `ssh-pty/ssh-sftp/ssh-monitor/ssh-exec` 改走 `/v1/conn/stream`，移到 `netd/cmd/sshmon-netd/conn_clients.go`。

**mobile 侧收尾**（按 P1-00 §10 Q27 修订）：`BridgeManager` 自己的 SSH 运行时（连接池、Broker、Planner、collector、terminal、exec、sftp 的 `SMMobile_*` 导出）在删除提交里移除。cbridge 只新增一个导出 `SMConn_Connect() -> int32 fd`：返回 socketpair 的一端，Go 在另一端用与 netd **同一个** `connsvc.Service` 的 `http.Handler` 提供服务（HTTP、SSE、101 升级都相同）。`SMConn_Call` / `SMConn_Subscribe` / `SMConn_OpenStream` / `SMConn_Free` 作废。

## 5. 存量大文件排期（只在相关卡里拆，不单独开重构卡）

| 文件 | 行数 | 由哪张卡拆 | 去向 |
| --- | --- | --- | --- |
| `netd/pty_sessions.go` | 2685 | **P1-03**（第 3 节） | `mesh/ptyhost` |
| `netd/native_ssh*.go` | 1904 | **P1-03** | `mesh/connsvc`，原文件删除 |
| `netd/streams.go` | 814 | **P1-03** | `mesh/frame` + `netd/inbound_streams.go` |
| `mobile/manager.go` | 2412 | **P1-03** 删除提交 | SSH 部分删除；Mesh 控制面留下的部分 < 500 行 |
| `netd/control.go` | 1960 | P1-03 只拆出它要动的 bridge 段；其余在 P2-01 | 按路由组：`control_auth.go`、`control_peers.go`、`control_bridge.go`… |
| `netd/daemon.go` | 4780 | P2-01（会话 / 生命周期）、P3-04（信令） | `daemon_lifecycle.go`、`daemon_directory.go`、`daemon_signal.go`、`daemon_session.go` |
| `netd/magicsock.go` | 3573 | 阶段 2 结束前单开一张 Go 卡 | 路径选择、中继、打洞、端点发现分文件 |
| `netd/metrics.go` | 2210 | P2-08 前 | 采集器按平台与指标分文件 |
| `agent/policy.go`、`agent/adapters/*`、`agent/quota.go`、`agent/resume_scheduler.go` | 1400–3600 | P3-01 / P3-05 | 每个 Adapter 拆成 discover / launch / parse / quota |
| `server/handlers_team.go`、`dispatch/dag.go` | ~2000 | P4-00（大概率随 M5 / 编排删除） | 删除或重写 |
| `sshcore/pool.go`、`sshcore/portforward.go` | 1440 / 1267 | P1-03 顺手拆 portforward（BACKLOG 已登记）；pool 在 P2-01 | 按职责拆 |

## 6. P1-03 执行顺序（每步各自全绿再进下一步）

1. **3a** `mesh/frame` 与 `mesh/ptyhost` 纯搬迁（第 2、3 节），加上文件大小门禁脚本。
2. **3b** `mesh/connsvc` 骨架：会话表、票据、SSE、管理类路由，以及 golden 契约测试接到真实 handler。
3. **3c** 四种流 + 生命周期接线（探活、重连、路由刷新）。
4. **3d** OpenSSH 托管（`ptyhost` + askpass + `direct-dial`）。
5. **3e** cbridge `SMConn_*`。
6. **3f** 删除提交：`/v1/ssh/*`、`native_ssh*.go`、`LegacyPromptPoller`、mobile 旧 SSH 运行时与 `SMMobile_*` 的 SSH 导出。
7. **3g** `scripts/e2e/conn-*.sh`，以及 BACKLOG 里转给 P1-03 的杂项：`ForwardManager` 的重连策略改为必填、`wire.go` 拆分、`TestNoOSNetworkMutation` 改扫整个 `mesh/`、Windows 下 `sshcore` 的 vet。

## 7. 技术选型（2026-12-08 与用户逐项确认）

| # | 选型 | 用在哪里 | 结论 | 理由 / 被放弃的方案 |
| --- | --- | --- | --- | --- |
| T1 | **SSE** | App ↔ 本机 netd：`GET /v1/conn/events` 推送提示、状态、路由 | 保留 | 只需单向推送，回答走 POST；Swift 端是手写的 Unix socket HTTP 客户端（`URLSession` 不支持 Unix socket），SSE 按行读即可；`Last-Event-ID` 补发是格式自带的；两端零新依赖。放弃：轮询（延迟、耗电）、WebSocket（要自己补帧协议与补发）、gRPC 流（两端大依赖）。 |
| T2 | **cbridge = 进程内 HTTP**（修订 P1-00 §8 Q15） | iOS / MAS：Swift 调 `SMConn_Connect() -> fd` 拿到 socketpair 的一端，Go 在另一端用**同一个** `connsvc` 的 `http.Handler` 提供服务；释放只需 `close(fd)` | **改为此方案** | 原方案是 4 个函数（`Call` / `Subscribe` 回调 / `OpenStream` / `Free`），等于把 HTTP 语义在 C 接口上再翻译一遍，还要处理 cgo 回调（C 函数指针、跨线程、生命周期）。新方案只有 1 个函数，iOS 与 macOS 的 Swift 服务只差「怎么拿到 socket」，其余代码完全共用，SSE、流、错误码天然一致。 |
| T3 | **netd 充当 askpass** | OpenSSH 回退时，ssh 要口令、口令短语、指纹确认或 FIDO2 触碰提示 | 保留 | 原 `SSHMonAskpass` 已无源码；由 netd 接住才能进同一个 PromptBroker。**注意**：ssh 的提示是自由文本，要按文本分类。为此固定 `LC_ALL=C` 让文本稳定；`StrictHostKeyChecking=ask`；分类不了的一律按 `challenge` 原文透传，不猜测。 |
| T4 | **ControlMaster 复用** | OpenSSH 回退时，终端、exec、SFTP、监控共用一次认证 | 保留 | **注意**：macOS 的 Unix socket 路径上限 104 字节，App 容器路径很长，`ControlPath` 用短目录加 `%C`（连接参数哈希）；`sessions/close`、`servers/{id}/evict` 和 netd 退出时执行 `ssh -O exit`，不留后台 master 进程。 |
| T5 | **ProxyCommand=`netd direct-dial %h %p`** | OpenSSH 回退且需要绕过 TUN 或走 Mesh | 保留 | 和 sshcore 用同一个 Dialer（`IP_BOUND_IF` 单 socket 绑定），不改系统网络。放弃 OpenSSH 的 `BindInterface`：它只绑源地址，开着 TUN 时不能保证从物理网卡出去。 |
| T6 | **ProxyCommand 原生支持**（修订 P1-00 §7 #14 的回退触发条件） | ssh_config 里配置了 `ProxyCommand` 的主机（cloudflared、AWS SSM、`nc` 跳板等） | **新增** | 现在只要有 ProxyCommand 就整台主机降级到系统 ssh，于是端口转发（`opensshUnsupported`）、RTT、连接池、Lifecycle 重连在这些主机上全部失效。改为 sshcore 自己启动 ProxyCommand 子进程，把它的 stdin/stdout 当作连接（`%h %p %r %n` 按 OpenSSH 规则展开）。只在 `PlatformCaps.OpenSSH=true`（macOS 直装版）启用。之后 OpenSSH 回退只剩 FIDO2（未进 agent 的 `sk-` 密钥）、GSSAPI、PKCS#11、非托管 `ProxyJump`。 |

## 8. 设计第 4 节「iOS 与 macOS 共用 `connsvc`」的复审结论（用户授权 Claude 自行决定）

**采用**，附三条约束：

1. **没登录 Mesh 也能用。** iOS 的 SSH 不依赖 Mesh 登录；`connsvc.Service` 在 `SMMobile_Init` 时就创建，Mesh 相关 Hooks 通过闭包读取「当前引擎」，未登录时返回 `routeUnavailable`，不 panic。
2. **一次搬完，不并存。** mobile 旧 SSH 运行时（连接池、Broker、Planner、collector、terminal、exec、sftp 及对应 `SMMobile_*` 导出）与 netd 的 `/v1/ssh/*` 放在同一个删除提交里，与 P1-05 一起合并；在那之前不再给旧路径加任何功能。
3. **对端 PTY 续连的去向。** mobile 现有的对端 PTY 续连（`ReceivedBytes` / `ResumeOffset` 重挂）是 `Engine=netd` 的流内续连，迁入 `connsvc/stream_pty_peer.go`，归入 PTY 流自身的续连，不进 Lifecycle 的 1/2/4/8/16 s 策略（同时回答 BACKLOG 中 `mesh_client.go:1674-1918` 的裁定请求）。

T2、T6 修订了 P1-00 契约。P1-03 开工时同步写入 P1-00 §10，并在 P1-05 卡第 1 步把 `InProcessConnectionService` 改为「`SMConn_Connect` 取 fd，其余与 `DaemonConnectionService` 共用」。
