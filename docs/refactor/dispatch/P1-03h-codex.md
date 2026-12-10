你是 Codex，执行 AirTTY 重构任务 **P1-03h：每台主机一条 SSH 连接，删除车道（P1-00 §10 Q47 的 Go 侧）**。

**执行方说明**：本步只获准修改 `mesh/**`（`conn`、`sshcore`、`connsvc` 及其测试、`mesh/conn/WIRE.md`）。不得修改 `App/**`、`Packages/**`；SFTP 的让路算法属于 Swift，在 P1-05 5c-1 中实现。不修改 P1-00。不 commit。
产品尚无正式用户：不兼容旧版本，旧写法直接删除。

## 并行说明
P1-05 5c-1 同时在本工作区修改 Swift 代码（`Packages/**`、`App/**`），占用情况见 `docs/refactor/cards/ACTIVE.md`。本卡不得修改这些路径，也不得修改 `docs/refactor/BACKLOG.md`（范围外的问题写进本卡结果的「质询」）。只运行 Go 侧的验收命令，不运行 `./scripts/test-all.sh`（它会构建 Swift，而 Swift 代码可能正处于另一张卡的修改中途）。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-00-interface.md` §10 **Q47**（本卡依据），以及 Q35、Q41、Q42
3. `mesh/conn/WIRE.md`

## 现状（已核实）
- **sshcore 连接池**：`pool_fingerprint.go` 的连接身份包含 `lane=`，同一主机的 `interactive` 和 `bulk` 会各建一条 SSH 连接、各认证一次。`ActiveClient` 优先选 `interactive`（`pool.go` 约 1006–1044 行）。`dialTransport` 只给 `interactive` 设置低延迟选项（`pool.go` 约 170–190 行），`probe_transport.go` 固定用 `interactive`。
- **connsvc**：`tickets.go:41` 和 `http_internal.go:204` 按流的类型选车道（PTY 用 `interactive`，其余用 `bulk`）；`stream_lifecycle.go:104` 把车道写进 `req.PoolLane`。
- **conn**：`interfaces.go` 定义了 `LaneInteractive`、`LaneBulk`；`dialer.go` 的 `DialOpenSSH(ctx, plan, lane)` 把车道传给 `TransportHint.Lane`；`target.go` 中也有车道相关代码。OpenSSH 引擎的 ControlMaster 身份（`connsvc/openssh/master_identity.go`）不含车道，但第一个流的车道决定了这条共享连接的 socket 选项。
- **sockopt**：`applyLowDelayFD` 在 Darwin 上设 `SO_NET_SERVICE_TYPE = VI`、`IP_TOS` 低延迟，在 Linux 上设 TOS 低延迟。TCP 和 UDP 共用这个函数。

## 范围

### 1. 删除车道
- 删除 `sshcore.PoolLaneInteractive`、`PoolLaneBulk`、`NormalizePoolLane`、`ConnectionRequest.PoolLane`、`TransportHint.Lane`、`PooledClient.Lane()`、`poolEntry.lane`，以及连接身份中的 `lane=`。
- 删除 `conn.Lane`、`LaneInteractive`、`LaneBulk`，`DialOpenSSH` 和 `dialPlanStep` 去掉 `lane` 参数。删除 `connsvc` 中按流类型选车道的逻辑，以及 `ticket.lane`。
- 把 `ActiveClient` / `activeClientWithFingerprint` 的「优先 interactive」改为：一台主机身份只对应一个连接池条目，直接返回它。如果同一身份可能并存多个条目（例如重连交接期间），写明选择规则，并说明为什么不会出现长期并存。
- 删除 `pool_lane_qos_test.go`，以及其他测试中的车道断言。改写 `TestHTTPStreamTicketsSelectPoolLanes`：不同类型的流拿到同一个连接池条目。

### 2. 一台主机一条连接（身份统一）
- sshcore 连接池的身份与 OpenSSH ControlMaster 的身份必须**覆盖相同的维度**：目标端点、跳板链、凭据摘要、对端节点和服务、`DialCommand`。在结果中逐项列出对照。缺少的维度补齐；多出来的（例如 lane）删除。不要求两处共用同一个函数，但要各自写一个测试，断言「只是流的类型不同，身份相同」以及「换了凭据，身份不同」。
- 对同一身份的并发打开（例如终端和 SFTP 同时打开）要合并成一次拨号和认证。如果现有的 single-flight 已经保证这一点，就补一个测试证明（并发打开 PTY 和 SFTP，认证回调只调用一次，交互式提示只出现一次）；没有保证就实现它。

### 3. SSH 传输 socket 选项统一
- 新增 `sockopt.ApplySSHTransportTCP(conn)` 和对应的 `Control` 函数，供所有 SSH 传输的 TCP 拨号使用：sshcore 直连拨号、jump 首跳、`NetDialer` 中所有落到 TCP 的路径。
  - 设 `TCP_NODELAY`；
  - 设 `TCP_NOTSENT_LOWAT = 16 KiB`（Darwin 和 Linux 都有这个选项；其他平台不设，写在注释里）；
  - Darwin 设 `SO_NET_SERVICE_TYPE = NET_SERVICE_TYPE_RD`；
  - 不设 `IP_TOS` 和 `IPV6_TCLASS`。
- 删除 `ApplyInteractiveTCP` 和 `InteractiveTCPControl`。`applyLowDelayFD` 只保留给 UDP（`applyUDPFD`）使用；如果它只剩这一处调用，就内联进去。
- 测试：在真实 TCP 环回连接上用 `getsockopt` 读回 `TCP_NODELAY`、`TCP_NOTSENT_LOWAT`，以及 Darwin 上的服务类型。

### 4. 文档
- `mesh/conn/WIRE.md`：在已删除的传输字段清单中保留 `poolLane`（只能删除，不得回流）。增加一节「连接复用」，引用 Q47：一台主机一条连接、socket 选项、大数据只走 SFTP。

## 硬性要求
- Go 文件行数门禁通过（`./scripts/check-go-file-size.sh`）。
- 不修改系统网络配置：只允许设置单个 socket 的选项，不得调用 `route`、`networksetup`、`pfctl` 等。
- 不得出现「找不到就退回车道」之类的兜底，不得留下新旧并存的开关。
- 以下扫描在 `mesh/`（不含 `web/`）中零命中：
  ```sh
  git grep -n "PoolLane\|LaneInteractive\|LaneBulk\|NormalizePoolLane\|ApplyInteractiveTCP\|InteractiveTCPControl\|NET_SERVICE_TYPE_VI\|darwinNetServiceTypeVI" -- mesh ':!mesh/web'
  ```
  `darwinNetServiceTypeVI` 如果仍被 UDP 使用，可以保留，但要在结果中说明。

## 自查（写进结果）
1. 连接身份对照表：sshcore 与 ControlMaster 的各个维度。
2. 「终端 + SFTP + 监控 + exec 同时打开同一主机」时，拨号次数、认证次数、提示次数各是多少（用测试证明）。
3. 删除的符号和文件。
4. 还有没有补丁写法？有没有更好的设计？

## 验收
```sh
cd mesh && go vet ./... && go test ./... && cd ..
./scripts/check-go-file-size.sh
bash scripts/e2e/conn-smoke.sh   # 如存在；不存在就写明，并说明用哪个 E2E 替代
```
- 端到端：用 `scripts/e2e/lib/conn.sh` 的本机 SSH 夹具（密码认证），经真实 netd 同时打开 PTY、SFTP、监控和 exec。断言 sshd 只看到一次认证（数夹具的认证计数，或数 `/v1/conn/events` 中的 prompt 次数）。日志写到 `docs/refactor/phase-1-evidence/p1-03h-e2e.log`。

## 交付
- 在 `docs/refactor/cards/P1-03.progress.md` 末尾追加「3h（Codex）」一节，写明改动和删除的文件、符号，以及测试摘要。
- 日志写到 `docs/refactor/phase-1-evidence/p1-03h-test.log`。
