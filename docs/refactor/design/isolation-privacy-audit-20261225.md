# AirTTY 隔离与网络隐私专项审计记录（2026-12-25）

- **审计基线**：`/Users/y/data/ios/sshmon`，`HEAD = 7a330ee3`（`7a330ee31b2d53ab29827e0eee6d102b132bff78`），2026-12-25，只读代码审计（零源码改动）
- **审查方式**：Codex 两轮对抗辩论收敛（`/opt/homebrew/bin/codex`，`-s read-only -c model_reasoning_effort=high`，session `01a2ad7d-a40d-7353-8258-533e52bf637b`）
- **审计参照目标**：验证现行实现及规划中的阶段 3 是否满足严格边界——「TUN 绕过仅作用于 A↔B；不修改 A/B 两侧本地网络配置；B 上 AI 严格运行于 B 原始环境与网络；零暴露 A 的环境与网络」

---

## 1. 核心结论

1. **B 上 AI 的出站网络与运行环境严格归属 B（已满足）**：
   - 在全部 4 种连接模式（**直连 SSH `sshcore`**、**OpenSSH 回退 `/usr/bin/ssh`**、**Mesh 直连**、**Mesh 中继**）下，B 上运行的 AI（Claude Code / Codex / Gemini / OpenCode / agy）**不会**经 A 的网络转发 AI API 流量，也**不会**继承 A 的 shell 环境或 A 的 AI 凭据。
   - B 的 AI 供应商仅能看到 **B 自身的出站网络/VPN/代理**（AirTTY 从不改写 `HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY`/`NO_PROXY`）以及 B 上 AI CLI 主动提交的内容（若 B 与供应商合谋，则披露给 B 的信息可被转交）。
   - **宿主 OS 网络配置未被修改**：A、B 两侧的 TUN 绕过严格使用 AirTTY 自有 socket 的单 socket 绑定（macOS `IP_BOUND_IF`/`IPV6_BOUND_IF`，`mesh/conn/bypass/bypass_darwin.go:67-115`；Windows `IP_UNICAST_IF`/`IPV6_UNICAST_IF`，`mesh/conn/bypass/bypass_windows.go:163-201`），并由静态门禁 `mesh/conn/bypass/no_os_mutation_test.go:93-108` 保护。
2. **对照「仅 A↔B TUN 绕过与零暴露」的严格目标存在 6 项经代码核实的缺口（尚未满足）**：
   - 包括未登录/仅直连 SSH 时的局域网路由端口映射与后台探测、TUN 绕过范围宽于 A↔B 且默认开启与失败回落、Mesh 控制面及本地 `c.sock` 在中继模式下仍向 B 暴露 A 的网络/设备身份、OpenSSH 回退 `~/.ssh/config` 凭据委派与 `SetEnv` 透传、远端 `PEER_PTY` 环境变量缺白名单及守护进程指纹、以及远端终端双向查询自动应答与 OSC 52 写入默认放行。
   - 上述 6 项缺口连同阶段 3 `ReverseHookTunnel` 约束，已收敛为 7 项结构性加固条目（`P0-1`~`P0-5`、`P1-1`、`P1-2`），按归属分流至 `ACC`、独立加固卡与 `P3-03`/`P3-04`（见第 5 节）。

---

## 2. 四种连接模式的可见性矩阵（现行代码）

| 观察者 | 直连 SSH（`sshcore`） | OpenSSH 回退（`/usr/bin/ssh`） | Mesh 直连（`netd` `PEER_PTY`） | Mesh 中继（`netd` `PEER_PTY`） |
| --- | --- | --- | --- | --- |
| **B 的 AI 供应商** | 仅可见 **B 自身出站 IP/网络** 及 B 上 AI CLI 提交的内容（注：若 B 与供应商合谋，披露给 B 的任何信息均可被转交）。 | 同直连 SSH。 | 同直连 SSH。 | 同直连 SSH。 |
| **B 的 Shell 与 AI 进程** | `SSH_CLIENT`/`SSH_CONNECTION`（A 的公网 IP，或经 `HOST_SSH` 时为 `127.0.0.1`）、`SSH_TTY`、`TERM`、`COLORTERM=truecolor`、协商的 `LANG`/`LC_CTYPE`（默认 `en_US.UTF-8` 或 B 自身 UTF-8）、终端查询自动应答（`XTVERSION`、`OSC 10/11`、`DA1/2`、`XTWINOPS`）。**无 A 的 shell 环境、无 `SSH_AUTH_SOCK`、无代理改写。** | 同直连 SSH；此外，在带 `SSHConfigAlias` 的新建未复用 `Script`/`Command`/`SFTP` 调用中，可见 `~/.ssh/config` 中被 B 侧 `sshd` `AcceptEnv` 放行的 `SetEnv`；若启用 `GSSAPIAuthentication` + `GSSAPIDelegateCredentials`，可见委派的 Kerberos 凭据。 | **无 `SSH_CLIENT`/`SSH_CONNECTION`**。继承 B 侧 `netd` 环境（含 `QUIC_GO_DISABLE_RECEIVE_BUFFER_WARNING=true`）+ `TERM` + `COLORTERM=truecolor` + B 的 UTF-8 `LANG` 及终端查询应答。**同 OS 用户的 `c.sock`（`0600`、无 token）**暴露 `/v1/status`（同账号 A 的 `Endpoints`/LAN/WAN/主机名）与 `/v1/conn/pty-sessions`（`Opener.DeviceName`），且 `session.json` JWT 可访问同账号 `mesh/server` 快照/片段。 | Shell 与 AI 进程层面与 Mesh 直连一致（`c.sock` 仍可看到来自信令的同账号 A 的 `Endpoints`/`LANSubnets`/`Hostname`）。 |
| **B 的 OS 与 `netd` / `sshd`** | A 的 TCP 出站 IP:port（若 `BypassTUN` 绕过 VPN TUN，则为 A 的物理 ISP IP；经 `HOST_SSH` 则为 `127.0.0.1`）、`SSH-2.0-Go` banner、提议的 SSH 公钥二进制（按 RFC 4252 §7 不含 `.pub` 注释）。 | A 的 TCP 出站 IP:port（或 `ProxyCommand`/`ProxyJump` 跳板）、`SSH-2.0-OpenSSH_*` banner、提议的公钥 / GSSAPI。 | A 的 UDP 公网/局域网 IP:port、Ed25519 公钥与 TLS 证书（`CN=<nodeID>`、`spiffe://.../node/<nodeID>`，证书本身不含主机名或 IP），以及经信令送达的完整 `NodeInfo`（`Hostname`、`Name`、`OSType`、`Endpoints`[LAN/WAN/IPv6/UPnP]、`LANSubnets`、`NATType`）——同账号经 `peers_snapshot`，**同账号与跨账号共享均经 `punch_start`**。 | 数据面 UDP/WSS 源地址为 `mesh/server`（`RelayAddr{NodeID}`），**非 A 的 IP**；但信令（`peers_snapshot`、`peer_update`、`punch_start`）**仍会把 A 的 `Endpoints`、`LANSubnets`、`Hostname`、`Name`、`OSType` 下发给 B 的 `netd`**。 |
| **第三方服务与本地局域网** | 当 `BypassTUN` 命中 Fake-IP 时条件触发公共兜底 DNS（`223.5.5.5`/`119.29.29.29`/`1.1.1.1`/`8.8.8.8`）。**另：即便 `netd` 未登录**，仍会发局域网 `SMLD` 组播信标（`239.255.77.83:41829`）、请求局域网路由器 PCP/NAT-PMP/UPnP 端口映射，且映射成功时访问公共 STUN（`bilibili`/`miwifi`/`cloudflare`）。 | 同直连 SSH，外加用户自配 `ProxyCommand` 联系的目标。 | 协调服务器、公共 STUN（`bilibili`/`miwifi`/`cloudflare`）、局域网组播、局域网路由器端口映射、条件触发公共兜底 DNS。 | 协调与中继服务器、公共 STUN、局域网组播、局域网路由器端口映射、条件触发公共兜底 DNS。 |

---

## 3. 六项经源码核实的缺口

### 缺口 1：未登录 / 仅直连 SSH 时仍修改局域网路由器端口映射并后台探测（对应 `P0-1`）
- **源码位置**：`mesh/netd/state.go:316-322`、`mesh/netd/daemon.go:380,2328-2332,2450-2470,2556-2578,2601-2614`
- **核实事实**：`EnablePortMap` 与 `EnablePublicSTUN` 默认均为 `true`，且 `runNATKeepaliveLoop` 与 `startLANDiscoverer` 启动时未检查 `d.session.LoggedIn`（空地址满足 `isLoopbackServerURL("") == false`）。只要启动 `sshmon-netd`，150ms 后即向局域网路由器发送 PCP/NAT-PMP/UPnP IGD 端口映射请求（实质修改局域网路由器端口转发表）、每 20s 发送 `SMLD` 局域网组播信标（`239.255.77.83:41829`），且一旦端口映射成功便向第三方公共 STUN 服务器（`stun.chat.bilibili.com`、`stun.miwifi.com`、`stun.cloudflare.com`）发送 UDP 探测。

### 缺口 2：TUN 绕过作用范围宽于 A↔B、桌面端默认开启且失败回落（对应 `P0-5`）
- **源码位置**：`mesh/connsvc/preferences.go:28-40`、`mesh/netd/conn_runtime.go:194-199`、`mesh/netd/daemon.go:2343-2344`、`mesh/netd/magicsock_startup.go:86`、`mesh/conn/bypass/bypass.go:36-42,920-986,1104-1173`、`mesh/conn/planner.go:248-262`、`mesh/netd/conn_preferences.go:8-26`、`mesh/netd/magicsock.go:529-540`
- **核实事实**：桌面端 `BypassTUN` 默认 `true`，覆盖范围涵盖直连 SSH、OpenSSH 首跳、MagicSock UDP、STUN、Mesh WSS 中继、协调服务 HTTP/WS 及条件触发的公共 DNS 兜底（`223.5.5.5`、`119.29.29.29`、`1.1.1.1`、`8.8.8.8`，`mesh/conn/bypass/bypass.go:36-42,920-986`）。单主机 `BypassOverride` 仅对 SSH 生效（`mesh/conn/planner.go:248-262`），不影响全局 Mesh socket（`mesh/netd/conn_preferences.go:8-26`）。绕过实现为尽力而为（失败时 fail-open 回落到 OS/TUN，`mesh/conn/bypass/bypass.go:1104-1173`、`mesh/netd/magicsock.go:529-540`）；而在 VPN TUN 环境下生效时，会把 A 的物理 ISP/CGNAT IP 暴露给 B、Mesh 服务器、STUN 与兜底 DNS。

### 缺口 3：Mesh 控制面与 B 本地 `c.sock` 向 B 泄露 A 的网络与设备身份，即便处于 Mesh 中继模式（对应 `P0-4`）
- **源码位置**：`mesh/netd/magicsock.go:1333-1415,1598-1628`、`mesh/netd/daemon.go:2870-2888`、`mesh/server/server.go:1011,1169-1176,1211-1229`、`mesh/server/signal.go:559-587`、`mesh/netd/daemon.go:1482`、`mesh/netd/control_unix.go:52`
- **核实事实**：
  - Mesh 向 `mesh/server` 上报 A 的 `Hostname`、`Name`、`OSType`、`Endpoints`（A 的局域网 IP、公网 IPv6、STUN 公网 IP:port、UPnP 公网 IP:port，`mesh/netd/magicsock.go:1333-1415,1598-1628`）和 `LANSubnets`（`mesh/netd/daemon.go:2870-2888`）。
  - `mesh/server` 经 `peers_snapshot`/`peer_update`（同账号，`mesh/server/server.go:1011,1169-1176,1211-1229`）以及 `punch_start`（`mesh/server/signal.go:559-587`）把上述元数据下发给 B——**跨账号共享以及数据面最终回落至 Mesh 中继时同样会触发**（`mesh/netd/daemon.go:1482` 调用 `triggerHolePunch`）。
  - B 本地 Unix socket `c.sock`（`mesh/netd/control_unix.go:52`，权限 `0600`、无 token）与 B 上 shell/AI 同属 B 的 OS 用户，同用户进程可直接请求 `/v1/status` 与 `/v1/conn/pty-sessions` 读取同账号 A 的 `NodeInfo`（局域网/公网 IP、子网、主机名）及 `Opener.DeviceName`，并可回连 A 默认开启的 `AllowHostMetrics: true` 端点，或持 `session.json` JWT 访问同账号 `mesh/server` 数据（快照、片段、工作区）。

### 缺口 4：OpenSSH 回退路径存在 `~/.ssh/config` 凭据委派与 `SetEnv` 泄露（对应 `P0-2`）
- **源码位置**：`mesh/connsvc/openssh/argv.go:199-210,279-335`、`mesh/conn/engine.go:174-175`
- **核实事实**：
  - 未传入 `-o GSSAPIDelegateCredentials=no`；若 `~/.ssh/config` 配有 `GSSAPIAuthentication yes`（该项在 `mesh/conn/engine.go:174-175` 主动触发 OpenSSH 回退）及 `GSSAPIDelegateCredentials yes`，A 的 Kerberos TGT 可被委派给 B。
  - `~/.ssh/config` 中的 `SetEnv`（位于 `Host`、`Match all` 或 `Match final all`）在 `PTY` 模式下虽被 `-o SetEnv=COLORTERM=truecolor` 覆盖，但在带 `SSHConfigAlias != ""` 的新建未复用 `Script`（`LC_ALL=C sh -s`，用于 `streamExec` / Remote Bot）、`Command` 与 `SFTP` 调用中**仍然存活**（已由 OpenSSH 10.3p1 `/usr/bin/ssh -G` 实测确认）。

### 缺口 5：远端 `PEER_PTY` 的 `req.Env` 缺少白名单且暴露守护进程环境指纹（对应 `P0-3`）
- **源码位置**：`mesh/ptyhost/env.go:14-75,119-198`、`mesh/netd/cmd/sshmon-netd/main.go:24`、`mesh/connsvc/stream_pty_peer.go:88`
- **核实事实**：
  - `ptyhost` 使用黑名单 `blockedPTYEnvKeys`，遗漏了 `HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY`/`NO_PROXY`/`SSH_AUTH_SOCK`；诚实的 AirTTY A 端仅发送 `{"COLORTERM":"truecolor"}`（`mesh/connsvc/stream_pty_peer.go:88`），但 B 侧宿主未用白名单防备被攻陷对端的注入。
  - B 上派生的 PTY 继承 B 侧 `netd` 守护进程环境（含 `QUIC_GO_DISABLE_RECEIVE_BUFFER_WARNING=true`，`mesh/netd/cmd/sshmon-netd/main.go:24`），剥离 `TERM`/`LC_*` 后再写入 `TERM`、`COLORTERM=truecolor` 与 UTF-8 `LANG`；虽仍属 B 侧环境，但与 B 的桌面登录 shell 并非逐字节一致。

### 缺口 6：终端双向查询自动应答与 OSC 52 剪贴板写入默认放行（对应 `P1-1`）
- **源码位置**：`Packages/SwiftTerm/Sources/SwiftTerm/Terminal.swift:2114-2118`、`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalAppearanceStore.swift:88`、`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionEventHandler.swift:91-96`
- **核实事实**：
  - OSC 52 剪贴板**读取**（`?`）已硬阻断（`Terminal.swift:2114-2118`），但 OSC 52 **写入**默认策略仍为 `.allow`（`TerminalAppearanceStore.swift:88`）。
  - 自动终端应答路径（`TerminalSessionEventHandler.swift:91-96`）会回复 `XTVERSION`（`SwiftTerm(1.0)`）、`DA1`/`DA2`、`OSC 4/10/11/12`（A 侧主题色）、`XTWINOPS 14t/15t/16t/18t/19t`（几何/单元格像素）、Kitty 键盘/图形协议及 `DECRQM`/`DECRQSS`/`DSR`。

---

## 4. 现行代码 vs 规划中的阶段 3（`peerNetd` / 零安装 `ReverseHookTunnel` / `ACC`）

### 4.1 现行代码边界
- **无反向 hook 隧道生产调用**：`OpenReverseHookTunnel`（`mesh/sshcore/reverse_hook_tunnel.go:140`）当前生产调用方为 **0**。
- **Hook 环境变量仅限本机**：`AIRTTY_HOOK_TOKEN` / `AIRTTY_HOOK_ENDPOINT` / `AIRTTY_SESSION_ID` / `AIRTTY_WORKSPACE_ROOT` 仅注入本机 `This Mac` PTY 与本机 Bot（`App/macOS/App/AppModel+WorkbenchSessions.swift:129-138`、`App/macOS/Workbench/Bots/WorkbenchBotStore+Execution.swift:235`）。
- **Remote Bot 无头执行**：Remote Bot（`App/macOS/Workbench/Bots/WorkbenchBotStore+Execution.swift:251-265`、`Packages/SSHMonKit/Sources/SSHMonCore/Bot/BotCLIInvocationBuilder.swift:172-203`）通过 `streamExec`（`LC_ALL=C sh -s`）运行，不注入 hook 环境变量、不建反向隧道（仅在走 OpenSSH 回退别名时受缺口 4 的 `Script` 模式 `SetEnv` 影响）。
- **SSH 凭据隔离**：P2-09 按需拉取模型保证 SSH 凭据不序列化到 JSON（`mesh/conn/credentials.go:178-180`、`mesh/sshcore/credential_source.go:57-61`）、不上传 `mesh/server`，且 OpenSSH 临时身份文件在 `OnAuthDone` 立即删除（`mesh/connsvc/openssh/argv.go:172-177`）。

### 4.2 规划中的阶段 3 与专项（`docs/refactor/TASKS.md:58-67`，当前均为 `⬜`）
- **`peerNetd` 模式**（`P3-00-interface.md:1912-1923`）：由 B 侧 `netd` 在 B 本地独立持有发现、Broker、hook 监听与 AI 凭据（`P3-account-switching.md:16,25-33` 明确禁止跨机传输 AI 凭据），**无 B→A 反向 hook 隧道**，应作为零跨宿主隧道的默认基线。
- **零安装 `ssh` 模式**（`P3-00-interface.md:1925-1957`）：有意打开 `ReverseHookTunnel`（B 上 `SSH -R 127.0.0.1:<ephemeral>` → A 的本机回环 hook 监听）并向 B 上 AI CLI 注入按次生效的 `AIRTTY_HOOK_TOKEN` / `AIRTTY_HOOK_ENDPOINT` / `--settings`。该模式仍**不会**代理 B 上 AI 供应商流量（`Proxy: nil`，不改代理环境变量），但引入一条有意的 B→A 回环应用信道，并向 B 上 AI 暴露其受 AirTTY 管控。
- **账号与远程访问专项 `ACC`**（`docs/refactor/design/mesh-membership.md`）：将本机宿主与 `MeshRuntime` 解耦（离线时销毁 Mesh 网络生命周期），以按 `(server, account)` 随机生成的设备身份替换硬件派生确定性 `NodeID`（`mesh/netd/machine_id.go:64-82`、`mesh/netd/state.go:192-197`），并落实逐能力询问/拒绝的 `RemoteAccess`。

---

## 5. 收敛后的结构性加固方案与目标轨道（2026-12-26 ACC v4 拍板冻结更新）

| 优先级 | 归属模块 | 对应缺口 / 阶段 | 结构性修复方案（不打补丁） | 目标轨道 |
| --- | --- | --- | --- | --- |
| **P0-1** | `mesh/netd`（`portmapper*.go`、`state.go`、`daemon.go`、`magicsock.go`、`ACC` `MeshRuntime`） | 缺口 1 | 拆两步终态落地（PB-7）：① **`HARD-P0-1a`**（立即可派，独占 `portmapper*.go`、`state.go` 默认值与旧偏好迁移、`net_prefs_test.go`、`MeshDaemonModels.swift`）：PortMapper 单一所有者、有限租约、删除永久 UPnP 映射回退（`portmapper.go:634-648`）、Close 封闭迟到 `storeMapping`、Go/Swift 默认与缺字段解码 `EnablePortMap=false` & 第三方公共 STUN 默认关（保留协调服自带双端口 STUN `stun.go` UDP 3478/3479；`daemon.go:2631`/`magicsock.go:1529` 现已消费 `prefs.EnablePublicSTUN`，不与 `M1-I`/`HARD-P0-5`/`M2` 抢文件）；② **`P0-1b`**（`ACC M2`）：`lanDiscoverer`、`PortMapper`、STUN 完整迁入 `MeshRuntime`，Offline 零 socket / 零探测（M1 先将 Broker/Hook/ResumeScheduler 迁至 `LocalHost`）。 | **`HARD-P0-1a`（独立卡立即） + `ACC M2`（P0-1b）** |
| **P0-2** | `mesh/connsvc/openssh/argv.go` | 缺口 4 | 已在主线合入完成（提交 `63ea8664`、`45331189`、`b2e762f5`）：默认传 `-o GSSAPIDelegateCredentials=no` 并覆盖 `Script`/`Command`/`SFTP` 全路径 `SetEnv` 中和。`ACC M3` 连接作用域迁移时将其真实 `ssh -G` 与 ControlMaster 用例列为必跑回归门。 | **✅ 已完成（M3 留回归门）** |
| **P0-3** | `mesh/ptyhost/env.go`、`launch.go`、`process_*.go`、`sshmon-netd/main.go` | 缺口 5 | 撤销原独立卡，并入 **`ACC M1`（`ACC-01-C`）**：在 `RemoteAccess` 边界定义严格类型化 `RemoteTerminalOptions` 白名单（覆盖 `PEER_PTY` 与 `PTYCtrlCreateSession` 双入口，仅允许 `COLORTERM` + 校验过的 UTF-8 `LANG`/`LC_*`，阻断代理与 `SSH_AUTH_SOCK`），并从派生 PTY 基础环境剥离 `QUIC_GO_DISABLE_RECEIVE_BUFFER_WARNING`。 | **`ACC M1`（`ACC-01-C`）** |
| **P0-4** | `mesh/netd`、`mesh/server`（+ `ACC`） | 缺口 3 | 拆三份按序交付：① 随机设备身份（`ACC M2`）；② 显式能力同意（`AllowHostMetrics` 默认禁止、首次引导开启，云端快照上传独立开关默认关，D3/D15，落 `ACC M1/M2`）；③ **Relay-Only 隐私模式**（`ACC M2-R`：`privacyMode + privacyRevision` 事务清服务端旧候选、独立 `relay_wake`、立即关闭存量直连并禁直连降级、**跨账号共享默认仅中继** D17）。同 OS 用户 `c.sock` 不加令牌（PB-8），统一在服务端按查看方源头裁剪投影。 | **`ACC M1 / M2 / M2-R`** |
| **P0-5** | `mesh/conn/bypass`、`mesh/connsvc/preferences.go`、`mesh/netd/conn_preferences.go` | 缺口 2 | 独立卡 **`HARD-P0-5`（EGRESS）**，列为 **ACC 发布阻断门**（D14，不阻塞 M1 开工）：消费 ACC M0 冻结的按目的分类出站接口 `EgressPurpose`，解耦单主机 SSH 与全局 Mesh 绕过，公共 DNS 兜底与公共 STUN 改为显式开启与披露，区分 best-effort 与 strict egress；与 M2 串行交接共享接线文件，禁止两处各写 `refreshMeshBypass()`。 | **独立加固卡 `HARD-P0-5`（ACC 发布阻断门）** |
| **P1-1** | `Packages/SSHMonKit`、`Packages/SwiftTerm` | 缺口 6 | 独立 Swift 卡 **`HARD-P1-1`**（零 ACC 依赖，立即可派）：远端默认 `osc52Policy` 由 `.allow` 改为 `.confirmToast`（或 `.block`）；集中收口远端终端查询应答策略（`XTVERSION`、`OSC 10/11`、`XTWINOPS` 等）。 | **独立加固卡 `HARD-P1-1`（立即可派）** |
| **P1-2** | 阶段 3（`P3-03` / `P3-04`） | 阶段 3 零安装隧道 | `ReverseHookTunnel` 必须受按次生效（per-attempt）令牌、严格回环校验与 UI 显式披露 B→A hook 信道约束；保持 `peerNetd` 作为零跨宿主隧道的基线方案。 | **`P3-03` / `P3-04`** |
