# 对抗审查（只读）：ACC 账号与远程访问专项（v3）+ 隔离隐私 P0 合流方案

- **审查基线**：当前工作区 `HEAD`（只读代码核验，不得修改任何文件，不跑写入性命令）
- **审查纪律**：严格遵循 `AGENTS.md` 设计与审查纪律 #1–#8（单一所有者、结构化作废、不打补丁、不留新旧并存、P0 仅限安全/数据丢失/材料错给、P1 仅限用户可见功能失败、其余 P2，全部代码引用必须亲自读过并写精确 `文件:行`）
- **必读设计文档**：
  1. `docs/refactor/design/mesh-membership.md`（ACC v3 草案）
  2. `docs/refactor/design/isolation-privacy-audit-20261225.md`（隔离与隐私审计，重点 P0-1、P0-3、P0-4、P0-5）
  3. `docs/refactor/dispatch/MEMBERSHIP-design-codex.last.md`（v2 审查结论——不要重复已收敛项，重点审查 v2→v3 变化与新增功能引入的新漏洞）
  4. `docs/refactor/TASKS.md`（ACC 行与 P3-04 账号边界验收补充）
  5. `docs/refactor/cards/P2-09-pull-contract.md`（P2-09 按需拉取契约，须保留其不变量）

---

## 一、已由用户拍板的前提（不要反复推翻，请围绕其后果做对抗攻击）

1. **本机优先**：本机工作（本机终端、直连 SSH、本机 AI 代理/审批、存档/布局/偏好）由 `LocalHost`（`LocalHostID`）独占，离线与换号均完全连续。
2. **登出不删设备身份（推翻 v2）**：设备身份按 `(server, account)` 随机生成并持久保存；**登出 = 下线暂停**（身份、共享、授权保留），**重新登录 = 同设备上线恢复**，**换号 = 当前下线保留 + 另一账号以自身设备身份上线**；**仅「移除设备」销毁身份**（执行前列出将作废的共享）。
3. **进程拆分在里程碑 6**：阶段 3 才把直装版 `MeshRuntime` 拆成独立 `meshd`（MAS/iOS 仍进程内），里程碑 1–5 不以进程拆分为前置。
4. **当前已落地的最新基线**：`MAC-restore-control`（存档控制租约与终态提交边界）与 `TERM-size-A/B/C` 已合入主线，审查请基于当前实际代码而非旧提交记忆。

---

## 二、重点对抗审查维度（对照真实源码 `mesh/netd/**`、`mesh/server/**`、`mesh/ptyhost/**`、`mesh/connsvc/**`、`mesh/mobile/**`、`mesh/proto/**`、`Packages/SSHMonKit/**`、`App/**`）

### 维度 1：共享（Shares）的权限模型、边界与一致性
请结合 `mesh/server/handlers_shares.go`、`mesh/netd/inbound_grants.go`、`mesh/netd/inbound_stream_auth.go`、`mesh/netd/pty_inbound.go`、`mesh/ptyhost/{caller,ctrl,arbitration,close_verdict}.go`、`mesh/netd/{sftp,host_ssh,local_forwards_inbound,inbound_streams}.go` 逐项攻击：
1. **单会话共享 vs 整台 Mac 共享**：
   - 现有 `ptyhost` 中 guest 只能访问自己创建的 `s.grantID != ""` 会话且禁止宿主 owner 附着（`caller.go:88-96`）。当共享一个**已存在的本机会话**（单会话共享）时，owner 与 guest 的控制权仲裁（只看 vs 可操作）、会话退出/重命名/分屏/重连如何定义？如何防止单会话共享经 `StreamPeerPTYCtrl`（`list`/`create`/`terminate`/`rename`）或 `StreamPeerSFTP` 越权访问其他会话或宿主文件系统？
2. **统一能力表拆分与交集**：
   - 草案将能力拆为：查看状态与监控｜终端（只看 / 可操作）｜管理会话｜文件传输｜SSH 到本机｜端口转发（指定端口）｜访问本机局域网（限定网段）｜审批 AI 代理（阶段 3）。
   - 现有代码把 PTY / PTYCtrl / SFTP 全部绑在单个 `AllowHostPTY` 布尔值上。拆开后，本机偏好（三档：允许 / 每次询问 / 禁止）、共享能力、服务端策略签名（`VerifyNodeSelfPolicy` 防远端提权）三者如何做交集裁定？特别检查 `StreamPeerHello` 与 `PTYCtrlInspectSession`/`PTYCtrlListInfo` 的信息披露边界。
3. **「每次询问」60 秒确认弹窗的协议与安全漏洞**：
   - 谁持有待确认请求队列？一个远端连接并发开多条流（PTY + metrics + SFTP + control）或断线重连风暴时，弹窗如何去重/防 DoS 刷屏？60 秒等待与现有 `handleInboundStream` 读头超时、QUIC idle timeout、客户端拨号超时、Mac 锁屏/无 GUI 前台/App 未启动等场景如何配合？
   - 「允许这一次」的授权作用域是什么（单流？单会话？还是该连接？可续接后端断线重连算同一次还是新一次？）？「始终允许这台设备」按什么键持久化（`(server, account, peerNodeID, peerPubKey, capability)`？跨共享生效还是仅限自己设备？移除/换钥后如何自动失效？）。
4. **领取次数、同时会话数、延长有效期**：
   - 现有 `registerGrantStream`（`inbound_grants.go:86-99`）按**活跃流数**计 `MaxSessions`，与 `PTYCtrlCreateSession` 无流后台会话、可续接后端、同一接收方多台设备并发如何对齐？
   - 现有签发逻辑在 `shareGrantToProto` 把接收方账号全部已批准节点公钥打进固定 `ExpiresAt` 的签名票据。**延长有效期**后旧票据本地已过期但目录延长、或票据未过本地先到期时如何保证单一真相？
5. **单人撤销、整共享撤销、离线暂停与服务端/宿主脑裂**：
   - **脑裂攻击**：Mac 离线（或仅与服务器断联但仍在局域网可达）时，用户在手机/Web 上撤销某接收方或整个共享；随后接收方持未过期签名票据尝试局域网直连 Mac，或 Mac 上线初期尚未拉完 `/api/v1/shares` / 撤销列表时直连打入——现有 `maxPersistedRevokedEntries` 裁剪与票据有效期会留下什么窗口？结构上怎么封死？
   - **离线暂停 vs 托管工作生死**：v3 规则说「登出时共享暂停，上线恢复」，又说「撤销只结束依赖该访问的东西」。如果某外部 guest 在 Mac 上创建了远端 shell（或可续接 SFTP/HostSSH/Subnet 后端），当 Mac 登出 Mesh 时，这些 guest 进程是**立即终止**还是**保留等上线**？若保留，算不算破坏「下线即关闸」？请明确指出设计歧义。

### 维度 2：设备身份（Device Identity）与 v2→v3 变更引入的新风险
请结合 `mesh/netd/{state,daemon,daemon_startup,tls_identity,machine_id}.go`、`mesh/server/{handlers_nodes,handlers_auth,server}.go`、`mesh/mobile/{mesh_engine,mesh_auth}.go`、`App/iOS/Stores/AuthStore.swift` 攻击：
1. **v2→v3 身份持久化带来的不变量退化（极其关键）**：
   - v2 中「登出删身份、重登换新 NodeID+密钥」自动顺带作废了旧控制租约、旧可续接后端、旧票据、旧 P3-04 审批投递、旧 QUIC 会话。
   - v3 改为「同 `(server, account)` 永久保留同一个 `NodeID` + Ed25519 密钥对」后，**A→B→A 切回同一设备时**：哪些状态**必须恢复**（设备身份、未撤销共享、设备名），哪些状态**绝对不能复活**（旧控制租约 `ptyhost/close_verdict.go`、旧可续接后端、旧审批投递 P3-04、旧「允许这一次」确认、旧连接票据与凭据缓存）？如何用**独立的在线会话代次（如 `OnlineSessionID` / `MembershipEpoch`）**在结构上区分「设备身份」与「本次上线生命周期」？
2. **身份库键设计与边界**：
   - `(server, account)` 的精确主键应该是什么？URL 规范化、服务器换域名/反向代理、同 URL 重建服务器（不同 `serverPubKey`）、账号改名（`userID` vs `username`）会如何破坏键唯一性？
   - **远端移除设备**：用户在另一台设备（如 iPhone）点击「移除这台 Mac」时，Mac 可能在线也可能离线。Mac 再次上线或仍在局域网被直连时，如何可靠区分「被移除（必须永久销毁本机该 `(server, account)` 身份并清空关联授权）」vs「临时 401 / token 过期 / 登出」？若 Mac 尚未感知被移除，能否凭旧密钥重注册同一个 `NodeID` 绕过移除或绕过新设备审批？
   - **在所有设备上登出（Logout All）**：现有 `handlers_auth.go:264-275` 仅吊销单条 refresh token，JWT access token 在过期前依然有效，WebSocket 信令与已建立 QUIC 连接也不会断。v3 提出「在所有设备上登出」，服务端与客户端缺哪些机制（JWT 撤销/tokenVersion、强制断信令与中继、本地转离线但保留设备身份）？
3. **服务端彻底移除机器 ID 继承与存量迁移**：
   - 检查 `handlers_nodes.go` 中 `deduplicateOwnerNodesTx`、`replacedApprovedMachine`、`keyRotating` 绕过逻辑以及 `netd/state.go:192-196`、`mobile/mesh_engine.go:263-274`。删除确定性 NodeID 与机器 ID 继承后，存量用户升级（旧 `identity.json` 迁入新身份库）、节点配额（`MaxNodes` / License 限额）和移除设备前预检清单（`pre-flight share impact list`：列出将作废的共享及活跃人数）有哪些契约缺口？
4. **崩溃与并发写入安全**：
   - 身份库与在线状态机（`Offline → Connecting → Online → GoingOffline`）的持久化原子性：崩溃发生在「注册成功但本机未提交」「换号中途」「移除设备（服务端已删但本机未删，或反之）」「令牌刷新途中」时如何恢复？iOS 端 `MeshMobileEngine`（`restartDaemon`）与 `App/iOS/Stores/AuthStore.swift` 的双份凭据持久化如何统一为单一所有者？

### 维度 3：撤权、`RemoteAccess`、`MeshRuntime` 与隔离隐私 P0 合流
请对照 `isolation-privacy-audit-20261225.md` 与现行代码逐条核验：
1. **`RemoteAccess` 单一提交边界 & 删除 `CloseAll`**：
   - 核查所有入站入口（`inbound_streams.go`、`pty_inbound.go`、`sftp.go`、`host_ssh.go`、`local_forwards_inbound.go`、`inbound_tcp_bridge.go`）与 `ptyhost`（`attach_input.go`、`create.go`、`ctrl.go`、`detach.go`、`host.go`）：关闸提交后如何保证零新副作用且不误杀本机 `LocalHost` 会话？核查所有调用 `ptyManager.CloseAll()` / `resumableManager.CloseAll()` / `forwardManager.CloseAll()` 的位置，区分「进程退出」与「策略变更/下线」。
   - 核查 `ptyhost/caller.go` 去除 `Local` 自报和空 `hostUserID` 通配后的接口形态：本机控制面与 `RemoteAccess` 是否应通过不同类型/不同入口调用 `LocalHost`，而不是共用一个带 `Local bool` 的 `Caller` 结构体？
2. **P0-1（未登录零端口映射/局域网探测/STUN）**：
   - 核查 `daemon_startup.go`、`daemon.go`、`hibernation.go`、`conn_runtime.go`、`state.go` 中 `PortMapper`、`lanDiscoverer`、`EnablePublicSTUN` 的全部创建与唤醒点。把三者完全收入 `MeshRuntime` 且默认 `EnablePortMap: false` 后，还有没有离线后台探测或路由器端口映射残留路径？下线销毁 `MeshRuntime` 时是否同步撤销已建立的 UPnP/NAT-PMP/PCP 映射租约？
3. **P0-3（远端 `PEER_PTY` 环境变量严格白名单）**：
   - 核查 `mesh/ptyhost/env.go`、`mesh/netd/pty_inbound.go`、`mesh/ptyhost/ctrl.go`（别漏掉 `PTYCtrlCreateSession` 也能带 `req.Env`！）以及 `mesh/netd/cmd/sshmon-netd/main.go:24`。
   - 区分**远端入口（`RemoteAccess`：严格类型化白名单，仅允许 `COLORTERM` + 校验过的 UTF-8 `LANG`/`LC_*`，阻断代理/SSH_AUTH_SOCK 等注入）**与**本机入口（`LocalHost`：允许本机 App 注入 `AIRTTY_HOOK_*` 等受控变量）**；同时从派生 PTY 基础环境剥离 `QUIC_GO_DISABLE_RECEIVE_BUFFER_WARNING`。
4. **P0-4（真正隐私保护的 Relay-Only 模式 + 随机设备 ID + 能力默认冲突）**：
   - **明确核对设计文档间的直接冲突**：`mesh-membership.md §6` 写「默认：查看状态允许（`AllowHostMetrics: true`）」，而 `isolation-privacy-audit-20261225.md` P0-4 明确要求「取消静默默认 `AllowHostMetrics: true`」。同时检查 `mesh/server/snapshots.go` / `signal.go` 与 `mesh/netd/daemon.go:3238` 的影响，给出明确建议，并标出需用户拍板的项。
   - **真正 Relay-Only 隐私模式**（区别于现有仅供调试的 `AIRTTY_DEBUG_RELAY_ONLY=1`）：核查 `magicsock.go`、`daemon.go`、`server.go`、`signal.go`，若在 Relay-Only 下省略 `Endpoints`、`LANSubnets` 并抑制 `punch_request`/`punch_start`，还有哪些信道（如 `NodeInfo.Hostname`/`Name`/`OSType`、B 侧同用户 `c.sock`、STUN/PortMap/LAN discovery、路由回退、UDP Relay vs WSS Relay）会继续泄露 A 的网络或主机指纹？
   - 核查 `P0-5`（`BypassTUN` 出站范围与 `refreshMeshBypass()`）与 `MeshRuntime` 的边界：ACC 是否应保持接口干净以便独立 `P0-5` 卡无缝接入，避免两卡互相踩踏？
5. **P2-09 保留 & `connsvc` 连接作用域拆分**：
   - 核查 `mesh/connsvc/**`、`mesh/sshcore/**`、`mesh/netd/connsvc_hooks.go`、`Packages/SSHMonKit/**`、`App/**`：
     - 把全局动态 `current()` 替换为「本机长期连接池（直连 SSH）+ 随 `MeshRuntime` 的 Mesh 连接作用域」后，经 Mesh 跳板再 SSH（`Mesh → SSH` / `HOST_SSH` / `SUBNET_TCP`）、P2-09 定向凭据 provider 绑定（`AirTTY-Instance`、单次认证、禁止入站 peer/guest 触发本机取材）、`TerminalCheckpointLifecycle` 的 `staleWrite` 防护、`MAC-restore-control` 的本机租约续接，是否会因去账号键出现任何回归或安全退化？
6. **P3-04 登录绑定审批转发**：
   - 在 v3「同一 `NodeID` 跨登出保留」的前提下，验证 `TASKS.md` 中 P3-04 的要求（登出即关闭转发、A→B→A 不恢复旧授权、Broker 拒绝迟到决定、服务端撤销待处理项与命令）在 ACC 的契约中需要预留什么原语（例如 `OnlineSessionID` 贯穿节点上线、信令、服务端 inbox 与 Broker）。

### 维度 4：里程碑 0 → 里程碑 1–5 拆分与文件冲突审查
请严格审视 `mesh-membership.md §8`（以及合入 P0-1、P0-3、P0-4 后）的落地顺序：
1. **隐藏依赖与顺序倒置**：
   - 里程碑 1 写了「本机宿主 + RemoteAccess；能力三档；授权弹窗；删除 `CloseAll`」，而里程碑 2 才做「身份与在线（`MeshRuntime`）」，里程碑 4 才做「授权弹窗（界面）」。**这里存在明显的前后依赖或重复接线风险**：
     - 授权弹窗后端等待协议（M1）与 Swift UI 原型+接线（M4）如果跨三个里程碑，中间 M1–M3 期间「每次询问」默认档位会怎样工作（绝不能违反「零假按钮」或导致自己设备全部超时 60 秒不可用！）？
     - `P0-1`（把 `lanDiscoverer`/`PortMapper`/STUN 绑定到 `MeshRuntime`）究竟应该放在 M1（先做默认关闭）还是 M2（随 `MeshRuntime` 结构化落地），怎么避免打补丁？
     - `P0-3`（远端 `req.Env` 白名单）放 M1 是否最自然？`P0-4`（真正 Relay-Only 隐私模式）放 M2 还是独立卡？
     - 协议升级与兼容（`P2-11` 版本握手、老版本 iPhone / 老服务端与新 Mac netd 互通）必须在哪个里程碑冻结？
2. **里程碑 0（契约冻结）必须产出的清单**：列出具体要修改的既有契约文档（`PLAN.md`、`P2-00`、`P2-09`）与新契约（`ACC-00-interface.md`）必须锁死哪些数据结构、状态机、错误码、持久化格式、wire 协议与测试不变量。
3. **里程碑 1 的无文件冲突子卡拆分建议**：给出推荐的 M0/M1 子卡边界、各自独占的文件/包集合（确保两张并行卡不碰同一文件）、每张卡必须删除的旧符号，以及需要用户先拍板才能冻结 M0 的全部产品问题清单。

---

## 三、输出格式要求（中文，结构清晰，拒绝空话）

1. **总体结论**：`APPROVE` / `REVISE_BEFORE_SPLIT` / `REDESIGN`，一句话核心理由。
2. **P0 阻断缺陷**（安全 / 数据丢失 / 材料错给，含精确 `文件:行` 证据、反例场景、结构性修复方案）。
3. **P1 重要设计缺陷**（用户可见功能失败 / 协议或架构缺口 / 里程碑顺序死锁，含 `文件:行` 与修复方案）。
4. **P2 / 边界补充**（可记入契约细节或 BACKLOG 的项）。
5. **需要用户拍板的产品决策清单**（如 `AllowHostMetrics` 默认值冲突、离线时 guest 会话生死、单会话共享仲裁与只看边界、授权弹窗在无前台 App 时的行为、存量确定性 NodeID 迁移策略等，每项给推荐选项与理由）。
6. **修订后的里程碑 0–5 路线与 M0 / M1 无冲突子卡拆分方案**（明确纳入 P0-1、P0-3、P0-4 的归属，标明文件所有权边界与删除清单）。
