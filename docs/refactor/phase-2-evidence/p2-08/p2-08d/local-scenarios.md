# P2-08d（P1-07）本地自包含场景验收与阶段 1+2 符号删除审计

- **被测提交（HEAD）**：`5f6962a83684b5291e85c2640d673dd02b9669a1`
- **执行时间**：2026-12-26（UTC 00:48–01:02）
- **数据隔离**：全部实测均在独立临时目录 `/tmp/airtty-p208d.XXXXXX`（含隔离 `HOME` 与 `net_prefs.json`，禁端口映射与公网 STUN）及由 HEAD `5f6962a8` 现编的 `sshmon-netd 0.7.9` 与本地临时 `/usr/sbin/sshd`（OpenSSH_10.3p1）上执行；未读写、软链或连接 `~/Library/Application Support/AirTTY`、运行中 launchd `netd` 或用户 `~/.ssh/*`。

---

## 1. 本地自包含验收结论总览

| 项 | 结论 | 关键验证结果 | 证据日志 |
| --- | --- | --- | --- |
| `./scripts/e2e/selftest.sh` | **PASS** | `TestConnScripts` 全部 6 个子套件通过（`direct`、`openssh`、`script-wire`×4、`shared-password-transport`、`openssh-maintenance`、`scoped-trust-reset`），耗时 1.751s | [`selftest.log`](./selftest.log) |
| 定向 Go 真实进程测试 | **PASS** | `mesh/conn`（10 项）、`mesh/connsvc`（3 项，含 3 跳真实 `sshd` `ProxyJump` 与 `direct-dial` 原生 `ProxyCommand`）、`mesh/connsvc/openssh`（2 项）全部通过 | [`go-realprocess-tests.log`](./go-realprocess-tests.log) |
| **场景 ⑥**（Q28 `ProxyCommand` + OpenSSH 回退） | **PASS** | `ProxyCommand` 经原生 `engine=sshcore`、`kind=direct` 执行并有 wrapper 落地日志（`conn-direct.sh` PASS）；`GSSAPIAuthentication` 触发 `engine=openssh`（`conn-openssh.sh` PASS，`openssh fallback: gssapi`）；`fido2`（`selftest.sh` 实跑 + 独立 `netd` plan）、`pkcs11`、`proxyJump` 均返回 `engine=openssh` 与明确 `reason` | [`scenario-06-proxy-and-openssh.log`](./scenario-06-proxy-and-openssh.log)<br>[`selftest.log`](./selftest.log)<br>[`go-realprocess-tests.log`](./go-realprocess-tests.log) |
| **场景 ⑧**（主机指纹变更） | **PASS** | 同一 `127.0.0.1:<port>` 实时轮换 `sshd` 主机密钥 A→B：触发 `hostKeyChanged` 提示（含新旧指纹）；取消拒绝连接且保持 A 固定；`POST /v1/conn/trust`（`replace=false`）返回 HTTP `409 hostKeyChanged`；信任后替换信任库为 B（并按 K5-4 作废旧修订尝试），随后无提示重连成功 | [`scenario-08-hostkey-change.log`](./scenario-08-hostkey-change.log)<br>[`go-realprocess-tests.log`](./go-realprocess-tests.log) |
| **场景 ⑫**（Q47 单次认证） | **PASS** | 独立 `sshmon-netd` + 本地 `sshd` 上以 `Barrier(3)` 同时拉起 Terminal PTY + SFTP + Monitor（`inlineIdentity` 经 SSE 拉取私钥）：三路并发收发正常，3 个 `requestIds` 合并至同一 `flightId`，`sshd` TCP accept = **1**、`Accepted publickey` = **1**、SSE `credential` 提示 = **1**（另 `selftest.sh` 的 `shared-password-transport` 证明 PTY+SFTP+Monitor+Exec+Forward 同样 1/1/1） | [`scenario-12-single-auth.log`](./scenario-12-single-auth.log)<br>[`selftest.log`](./selftest.log) |
| **阶段 1 + 阶段 2 符号删除审计** | **PASS** | Go（`mesh/`）、macOS/iOS（`App/`、`Packages/`）全部目标旧符号及 `App/` 内 SwiftTerm `LocalProcess` 引用均为 **0**；唯一例外为 `windows/` 中 24 处 `MeshLinkType`（`P1-07.md` §0.2 已知豁免，不阻塞） | [`symbol-audit.log`](./symbol-audit.log) |

---

## 2. 本地场景细节摘要

### 2.1 `selftest.sh`（HEAD `5f6962a8`）
- `conn-direct.sh`：`{"kind":"direct","engine":"sshcore","rttMs":2,"bypassTUN":false}` → `PASS`
- `conn-openssh.sh`：`Plan reason: direct TCP; openssh fallback: fido2`、`{"kind":"direct","engine":"openssh","rttMs":-1,"bypassTUN":false}` → `PASS`
- `shared-password-transport`：真实 `netd` Unix socket 上 PTY + 并发 SFTP / monitor / exec / forward：`TCP dials=1, SSH password callbacks=1, SSE password prompts=1`
- `openssh-maintenance`：强制 OpenSSH 下终端、probe、deploy、幂等 deploy、TCP 转发、清空 sync 与 master 退出全部单次认证通过；换用已部署密钥免密码二连通过
- `scoped-trust-reset`：私网子网按目标重置仅删除对应作用域信任，保留直连同址信任

### 2.2 场景 ⑥（Q28 `ProxyCommand` + 真实 OpenSSH 回退）
- **原生 `ProxyCommand`（Q28）**：通过独立临时 `ssh_config`（`WithSSHConfigFile`，未改用户 `~/.ssh/config`）定义 `Host p208d-proxycmd`（`ProxyCommand <wrapper> %h %p`，wrapper 记录调用参数后 `exec /usr/bin/nc`）。
  - `POST /v1/conn/plan` 返回 `candidates[0] = {kind: "direct", engine: "sshcore", bypassTUN: false}`，`reason = "ProxyCommand"`。
  - `scripts/e2e/conn-direct.sh` 返回 `{"kind":"direct","engine":"sshcore",...}` + `PASS`，wrapper 日志落盘 `PROXYCMD_INVOKED host=127.0.0.1 port=<sshd_port>`，证实代理进程真实被 `sshcore` 执行。
- **真实 OpenSSH 回退触发**：
  - `GSSAPIAuthentication yes`（`p208d-gssapi`）：`scripts/e2e/conn-openssh.sh` 实连本地 `sshd` 返回 `Plan reason: LAN private/local address; openssh fallback: gssapi`（公网/TEST-NET-1 目标 plan 为 `direct TCP; openssh fallback: gssapi`）、`engine=openssh` + `PASS`。
  - FIDO2 `sk-` 密钥：独立 `sshmon-netd` plan 返回 `engine=openssh`（`openssh fallback: fido2`）；`selftest.sh` 实跑 `conn-openssh.sh` `PASS`。
  - `PKCS11Provider` 与非托管 `ProxyJump`：plan 分别返回 `openssh fallback: pkcs11` 与 `kind=jump, via=["192.0.2.20:2201"], openssh fallback: proxyJump`。
  - `TestP209R34ProxyJumpCertificate`（`go-realprocess-tests.log`）实跑 3 跳 `/usr/sbin/sshd` + `ssh -G -F` 非托管 `ProxyJump` + 证书认证 `PASS`。

### 2.3 场景 ⑧（主机指纹变化）
在独立 `sshmon-netd` + 本地 `/usr/sbin/sshd` 上验证完整状态机：
1. 首次交互连接（密钥 A）：收到 `hostKeyUnknown` SSE 提示（`fpA`）→ 接受 → 执行命令 `HOSTKEY_A_OK` 成功，`GET /v1/conn/trust` 仅记录 `fpA`。
2. 同一 `127.0.0.1:<port>` 将 `sshd` 切换为密钥 B（`fpB != fpA`）并驱逐连接池。
3. 再次交互连接：收到 `hostKeyChanged` 提示（`previousFingerprint = fpA`，`fingerprint = fpB`）→ 回答 `{"accepted": false, "reason": "cancelled"}` → 流返回 `cancelled`、命令未执行、`GET /v1/conn/trust` 仍保持 `fpA`。
4. 直接 `POST /v1/conn/trust`（`publicKey=keyB, replace=false`）被拒绝，返回 HTTP `409`（`code: "hostKeyChanged"`, `stage: "hostIdentity"`）。
5. 再次交互连接：收到新的 `hostKeyChanged` 提示 → 回答 `{"accepted": true}` → 信任库替换为 `fpB`（并按 K5-4 推进 trust revision 作废旧修订尝试，返回 `policyDenied`）。
6. 重连（非交互新握手）：零提示直接成功，输出 `HOSTKEY_B_RECONNECT_OK`（`exitCode: 0`）。

### 2.4 场景 ⑫（Q47 同时打开终端 + SFTP + 监控严格只认证一次）
在独立 `sshmon-netd` + 本地 `/usr/sbin/sshd`（仅公钥认证，启用 `internal-sftp`）上使用 `inlineIdentity`（私钥不落盘给 `netd`，必须经 SSE provider 拉取），以 `Barrier(3)` 同时发起三路建连并保持并发存活校验：
- **Terminal (PTY)**：`kind=lan, engine=sshcore`，写入命令并读回 `Q47_PTY_VERIFIED`。
- **SFTP**：完成 `SSH_FXP_INIT`（v3）与 `SSH_FXP_REALPATH(".")`，返回真实目录路径。
- **Monitor**：收到 `SM2\t{"kind":"route",...}` 与采样行 `SM2\t{"kind":"sample","marker":"Q47_MON_VERIFIED"}`。
- **认证与传输计数**：`sshd` TCP accept = **1**、`Accepted publickey` = **1**、`netd` SSE `credential` prompt = **1**（单条 prompt 内 `requestIds` 同时聚合了三路请求 ID）。

### 2.5 阶段 1 + 阶段 2 符号删除审计
详见 [`symbol-audit.log`](./symbol-audit.log)：
- `mesh/`、`App/`、`Packages/` 中 `git grep -w` 均为 **0**：
  - 阶段 1：`MeshLinkType`、`SSHEngineMode`、`MobileChannelTransport`、`resolvesToBypass`、`bootstrapDirectClientSSHIfNeeded`、`NativeSSHPromptBridge`、`dialTCPForLane`、`parseNetstat`（含前缀 `parseNetstat*`）
  - 阶段 2：`LocalPTYMasterIO`、`LocalPTYProcessTransport`、`MobileTerminalRowShaper`、`PersistentPTYSessionStore`，以及 `App/`（及 `Packages/SSHMonKit/`）中的 SwiftTerm `LocalProcess` 引用
- 全仓（排除 `docs/`）唯一残留：`windows/` 下 24 处 `MeshLinkType`（C# 客户端），属 `P1-07.md` §0.2 已登记豁免项。

---

## 3. 待用户真机完成的 P1-07 场景清单（Ready-to-Run）

> **开始前向用户确认**（`HANDOFF-20261224-evening.md`）：
> 1. 公网主机在 SSH Mon 里的主机名 / 地址 / 用户名及认证方式；
> 2. 第二台 Mac 是否在同一 Wi-Fi、已登录同一 Mesh 账号且允许 PTY 访问（记录对端 `peerNodeId` 与中继区域 ID）；
> 3. iPhone 真机是否已安装对应构建且登录同一账号。
>
> 下列命令中 `SOCK="$HOME/Library/Application Support/AirTTY/run/c.sock"` 仅用于**用户在验收机上操作真实签名版 App 时的用户态验收**；若控制套接字落到 fallback 路径，以 `netd` 实际监听路径为准。录屏/截图建议保存至 `docs/refactor/phase-2-evidence/p2-08/p2-08d/`。

| # | 场景 | 执行步骤 / 验收命令 | 判定标准 | 需收集证据 |
| --- | --- | --- | --- | --- |
| **①** | 公网主机直连 | 1. 在 App 中打开公网主机的终端、SFTP、监控。<br>2. 运行：<br>`AIRTTY_E2E_CONTROL_SOCKET="$SOCK" AIRTTY_E2E_HOST="<公网IP或域名>" AIRTTY_E2E_USER="<用户>" ./scripts/e2e/conn-direct.sh`（按需附加 `AIRTTY_E2E_PORT` / `AIRTTY_E2E_IDENTITY_FILE` / `AIRTTY_E2E_PASSWORD`） | 输出 `kind=direct, engine=sshcore` 且 `PASS`；终端、SFTP、监控全部正常 | `conn-direct.sh` 输出 + 录屏 |
| **③** | 同一 Wi-Fi 下的 Mesh 节点 | 1. 两台 Mac 连同一 Wi-Fi，在 App 中连接对端 Mesh 节点。<br>2. 运行：<br>`AIRTTY_E2E_CONTROL_SOCKET="$SOCK" AIRTTY_E2E_PEER_NODE_ID="<对端节点ID>" ./scripts/e2e/conn-lan.sh` | 输出 `kind=lan, engine=netd` 且 `PASS`；UI 路由徽标显示「局域网」 | `conn-lan.sh` 输出 + 截图 |
| **④a** | 不同网络 Mesh：手机热点直连 | 1. 一台 Mac 切至手机热点（与对端不在同一局域网），打开对端终端。<br>2. 运行：<br>`AIRTTY_E2E_CONTROL_SOCKET="$SOCK" AIRTTY_E2E_PEER_NODE_ID="<对端节点ID>" ./scripts/e2e/conn-mesh-direct.sh` | 输出 `kind=meshDirect, engine=netd` 且 `PASS`；UI 徽标显示 Mesh 直连 | `conn-mesh-direct.sh` 输出 + 录屏 |
| **④b** | 不同网络 Mesh：强制中继与路径切换 | 1. App 菜单选「退出并停止后台会话」（⌥⌘Q）。<br>2. 终端执行 `launchctl setenv AIRTTY_DEBUG_RELAY_ONLY 1`，重新从访达打开 App（参见 `mesh/README.md` §3）。<br>3. 连接对端 Mesh 节点，运行：<br>`AIRTTY_E2E_CONTROL_SOCKET="$SOCK" AIRTTY_E2E_PEER_NODE_ID="<对端节点ID>" AIRTTY_E2E_RELAY_VIA="<中继区域ID>" ./scripts/e2e/conn-mesh-relay.sh`<br>4. 另测非强制模式下的热点↔Wi-Fi 切换，观察终端不断且徽标随路径变化。<br>5. **收尾务必清理**：⌥⌘Q → `launchctl unsetenv AIRTTY_DEBUG_RELAY_ONLY` → 重新打开 App | 输出 `kind=meshRelay, via=["<区域>","<对端>"]` 且 `PASS`；路径切换期间终端不断、徽标实时切换；收尾后恢复正常选路 | `conn-mesh-relay.sh` 输出 + 录屏 |
| **⑦** | Mac 休眠唤醒、切换 Wi-Fi | 1. 打开公网主机终端（可跑 `while true; do date +%T; sleep 1; done`），使 Mac 休眠 15–30s 后唤醒，并另测一次切换 Wi-Fi/热点。<br>2. 重连期间观察状态条，并键入一小段测试文字；再测一次远端 shell 被替换场景。 | 自动恢复且会话不丢；重连期间显示「正在重新连接…」、已等待时长和「立即重连」（Q42）；续接原 shell 时期间输入按序写出，换新 shell 时丢弃并提示（Q40）；同时记录 BACKLOG「快照重放后等待计时是否归零」的体察 | 录屏 |
| **⑨** | iPhone 真机连接同一批主机 | 在 iPhone 真机连接公网主机、LAN Mesh、热点/中继 Mesh | 路由徽标类型与 macOS 一致 | 截图 |
| **⑩** | iPhone 真机前后台切换 | iPhone 连接主机后切回主屏/锁屏等待 15–30s 再切回 App | 会话自动恢复，不要求重新认证 | 录屏 |
| **⑪** | Mesh 对端中途撤销授权 | 保持对端 Mesh 终端在线，在对端 Mac/设置中撤销该设备或共享授权 | 会话立即变为 `failed(policyDenied)`，显示撤销原因，**不进入重连循环**（Q35） | 录屏 |

> **附（可与 ① 同场顺手完成）**：P2-08b 遗留的「杀 `netd`（`kill -9`）后远端忽略 SIGHUP 进程（`tmux`/`nohup`）存活普查」手工步骤，见 `docs/refactor/cards/P2-08b.result.md`「手工验收 · 08d」。

---

## 4. 推迟项（不阻塞本次 P2-08d，记入报告）

依据 `docs/refactor/HANDOFF-20261224-evening.md` 与 `docs/refactor/cards/P1-07.md` §0.3：

1. **场景 ②（单跳与两跳跳板机）**：当前无真实跳板机环境，推迟真机验收（注：本地 3 跳真实 `/usr/sbin/sshd` `ProxyJump` 已在 `go-realprocess-tests.log` 的 `TestP209R34ProxyJumpCertificate` 通过，`scripts/e2e/conn-jump.sh` 线协议已在 `selftest.log` 的 `script-wire` 通过）。
2. **场景 ⑤（开启 Clash / Surge TUN 时直连绕过）**：当前无 Clash/Surge TUN 环境，推迟真机验收。
3. **120 Hz ProMotion 滚动**：当前测试机为 60 Hz 屏幕，推迟 120 Hz 真机验收（见 P2-08a）。
4. **MAS 本机终端**：随「App Store 版 Mac 发布」推迟（用户 2026-12-12 裁定）。
