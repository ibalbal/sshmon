# 账号与远程访问专项（ACC）· 设计定稿（v4）

- **状态**：**已冻结（2026-12-26 用户全部拍板 D1–D17，确认无外部存量用户）**。主接口契约见 [`cards/ACC-00-interface.md`](../cards/ACC-00-interface.md)。
- **演进与审查记录**：
  - v1/v2：`dispatch/ACCOUNT-scope-codex.last.md`、`dispatch/ACCOUNT-cards-review-codex.last.md`、`dispatch/MEMBERSHIP-design-codex.last.md`（v2「切回旧账号算新设备」「登出删身份」已由用户否决）。
  - v3 对抗审查：`dispatch/ACC-v3-design-codex.last.md`（Codex 6.3，`REVISE_BEFORE_SPLIT`，16 P0 / 7 P1）。
  - v3→v4 收敛对齐：`design/ACC-v3-decisions-opus.md`、`dispatch/ACC-v3-opus-vs-codex.last.md`（PB-1…PB-10 对齐，PB-3/PB-4 按 Codex 反例修正）及 2026-12-26 增量五点复核（基线 `c6db4e22`，含 `43543ff7` `NETD-notice-visibility` 衔接、服务端自带 STUN 与 TOTP 恢复码核实）。
- **定位与顺序**：独立专项，不属于 P2-08；M0 契约与波次 0 独立加固卡可先于/并行于 P2-08 收尾启动；`mesh/ptyhost/**` 严格按 **`P2-08 → ACC M1 → P3-00a`** 顺序推进。
- **工程标准**：最好的结构性架构，绝不打补丁，越写越简洁好维护（见 `AGENTS.md`）。

---

## 1. 问题总表与三个根因

| # | 现状问题（经源码核实） | 根因 |
| --- | --- | --- |
| 1 | App 封存审批，下次轮询又从 netd 拉回 | ① |
| 2 | 切号清空本机标签，存档、布局按账号删除（`AppModel+TerminalColdRestore.swift:345-391`） | ① |
| 3 | 会话目录键含当前账号，本机会话换号后身份改变（`TerminalSessionDirectory.swift:17-23`） | ① |
| 4 | 本机控制租约按账号匹配，切号后本机终端只读（`ptyhost/close_verdict.go:66-78`） | ① |
| 5 | 同步内容可能把 A 的片段上传给 B | ① |
| 6 | 登出后旧手机已附着的流仍可读写（`netd/daemon.go:1329`、`inbound_streams.go:67-73`） | ② |
| 7 | 关闭「允许远程打开终端」杀掉全部本机终端（`daemon.go:555` → `inbound_peer_registry.go:80` → `ptyhost/host.go:288-298`） | ② |
| 8 | 远端与本机共用入口，靠自报 `Caller.Local` 区分 | ② |
| 9 | 未登录时开的 shell 对任何远端开放（空 `hostUserID` 通配，`ptyhost/caller.go:74,115`） | ② |
| 10 | 连接业务每次动态取当前 daemon，旧业务借新网络（`netd/connsvc_hooks.go:25-64`） | ② |
| 11 | 登出不撤销共享，验票不核对账号；单人撤销后仍可凭原共享码重领（`handlers_shares.go:340-367`）；离线长期票据致撤销脑裂 | ③ |
| 12 | 令牌迟到刷新覆盖新账号（`daemon.go:2794-2808,2934,2956-2976`）；双份凭据写入（Go `session.json` + iOS `AuthStore`） | ③ |
| 13 | 同服务器换号 403（`server/handlers_nodes.go:278-285`） | ③ |
| 14 | 节点 ID 由机器 ID 派生（`netd/state.go:192-196`），服务器按机器 ID 继承审批（`handlers_nodes.go:133-146,454-486`） | ③ |
| 15 | 可续接后端断线后保留且跨授权复用（`resumable_manager.go:153-177,192-199`） | ③ |
| 16 | 离开/注册中途崩溃，旧身份或半登录状态复活 | ③ |
| 17 | 未登录仍发送 LAN 信标、公共 STUN 并修改路由器端口映射（含永久 UPnP 回退，`portmapper.go:634-648`） | ③ |

**三个根因**：
1. **把账号当成本机数据的主人**——AirTTY 是本机优先的软件。
2. **远端访问没有唯一入口与可撤销所有者**——网络层能处置本机工作，远端与本机走同一扇门。
3. **设备身份、上线生命周期与访问授权混为一谈**——导致 A→B→A 授权复活、撤权漏窗口、登出误毁身份。

---

## 2. 六维身份与所有权模型（冻结）

三条核心所有权原则：
1. **设备身份负责长期识别，上线身份负责本次访问的生死。**
2. **LocalHost 独占本机工作，RemoteAccess 独占可撤销的远端操作与资源。**
3. **服务端持有长期授权与设备状态的唯一真相，宿主在明确租约期限（120s）内实时执行。**

| 概念 / 类型 | 所有者 | 生命周期 | 落盘规则 |
| --- | --- | --- | --- |
| `LocalHostID` | `LocalHost`（本机宿主） | 本机安装与本机数据生命周期；不登录完整可用 | 持久 |
| `MeshPrincipal` | 账号与设备身份库 | `ServerIdentity`（受信服务器公钥指纹）+ 不可变 `userID` | 持久 |
| `DeviceIdentity` | 账号与设备身份库 | 该 `(ServerIdentity, userID)` 在本机的随机 `NodeID` + Ed25519 密钥对 + 设备名；`Provisioning → Registered → Removing → Removed`（终态）；**仅「移除设备」销毁** | 持久 |
| `OnlineSessionID` | `MembershipSupervisor` | 每次成功上线新生成、永不复用；普通 token 刷新与同次上线链路迁移不换代；登出/换号/移除/崩溃重启必换代 | **纯内存，永不落盘（PB-2）** |
| `AccessID` | `RemoteAccess` | 绑定宿主本次上线 + 已验证对端设备及其本次上线 + 一个授权来源（**逻辑对端访问**，Relay↔Direct 切换可续接，PB-3） | 纯内存 |
| 宿主会话身份 | `ptyhost.Host` | 复用宿主签发且永不复用的 `SessionID`（带宿主 epoch 前缀，`ptyhost/host.go:136-140`）+ `shellGeneration`（PB-10）；不新增独立 `SessionIncarnationID` 类型 | 运行期（元数据随存档） |

```text
App / 本机 CLI
   │ 本机控制面（仅本机；协议 3.0，M1-I 升版本）
   ▼
netd · LocalHost（本机宿主）
 ├─ 本机工作：本机 PTY · 直连 SSH 池 · 本机 Agent Broker / Hook / ResumeScheduler · 本机存档与布局（键：LocalHostID）
 ├─ 本机偏好：全局总闸「允许远程访问这台 Mac」+ 每账号一张三档能力表 + 自己设备「始终允许」表（宿主独占，无策略签名 PB-1）
 ├─ MembershipSupervisor（M1 先交内存骨架，M2 补身份库与服务端注册）：
 │    落盘仅：身份库 + 凭据 + 原子 desiredOnline(principalRef) + 带 operationID 的幂等待办
 │    启动永远 Offline；OnlineSession 纯内存（PB-2）
 └─ OnlineSession（0 或 1 个，下线整体封闭销毁）
      ├─ RemoteAccess（远端唯一入口，PB-4 Access.Run(Commit/Own) + Close 互斥关闸）
      │    ├─ 独立访问请求协议 RequestAccess → Pending → Allowed(accessID)
      │    ├─ AccessID（逻辑对端访问：附着、控制租约、关闭裁定、待确认请求、后端、配额）
      │    └─ 在线名单 · 立即断开 · 访问记录
      ├─ MeshRuntime（只管网络：信令、QUIC、中继、整份授权快照 + 120s 租约、按需探测/映射；阶段 3 M6 直装版拆独立 meshd）
      ├─ Mesh ConnectionScope（凡任意一跳依赖 Mesh 的连接全链挂于此）
      └─ 远程审批投递（P3-04 原语：ApprovalDelivery / CloseDelivery）
```

---

## 3. 四条硬规则与十项架构简化（PB-1…PB-10，已对齐冻结）

### 硬规则
1. 本机工作只有 `LocalHost` 能创建和结束；网络层无任何关闭本机工作的权限（彻底删除网络层 `CloseAll` 与 `terminateDisallowedBackends`）。
2. 远端一切操作只经 `RemoteAccess`，由宿主通过独立分型接口当场裁定；删除 `Caller.Local` 自报与空 `hostUserID` 通配。
3. 撤销访问或下线只结束依赖该访问的资源（外部访客 shell 立即终止；本机已有会话与自己设备创建的独立工作保留）。
4. 每样状态唯一写入者并随主人走：下线 = `OnlineSession` 整体销毁；连接规划时固定不可替换的 `ConnectionScope`，不再查询「当前」。

### 十项架构简化（PB-1…PB-10，经 Codex 对抗复核收口）
- **PB-1 删除节点自签策略**：能力三档仅 Mac 本机修改、由宿主 `RemoteAccess` 独占；删除 `SignNodeSelfPolicy / VerifyNodeSelfPolicy / PolicySignature` 及服务端提权拦截与策略回推合并；服务端只保存无签名只读展示投影，绝不替宿主批准任何实时访问（服务端存储的云端监控快照读取控制则由服务端依据权威 Share/Grant + 设备状态 + 宿主 `cloudMetricsUpload` 开关独立执行，见 D15 与 `ACC-00-interface.md §4.2`）。
- **PB-2 `OnlineSession` 纯内存不落盘**：落盘仅身份库、凭据、原子提交的 `desiredOnline` 与带 `operationID` 的幂等待办；进程启动永远 `Offline`，需要时全新上线得新 `OnlineSessionID`。
- **PB-3 键按所有者（逻辑对端访问）**：`AccessID` 绑定逻辑对端访问而非物理连接（Relay↔Direct、Wi-Fi↔蜂窝切换可重新验明双方上线身份后续接）；`BackendKey = AccessID + ScopeKey + StreamKind + 规范化已验证目标 + BackendID`；远端租约/关闭裁定/附着为 `AccessScope` 子对象。
- **PB-4 最小撤权原语 `Access.Run / Narrow / Close`**：`Access` 内按 `(capability, normalizedResourceConstraint)` 建立不可扩张子作用域；`Commit(step)` 在共享闸下核验根与子作用域后执行不可逆短步骤；`Own(res)` 在同一锁下登记资源，任一已封则当场关闭该资源并返回 `accessRevoked`；`Narrow()` 封闭被收窄的子作用域而保留无关能力；`Close()` 幂等封闭根与全部子作用域 → 取消 ctx → 锁外关已登记资源 → 等在途 `Run` 返回。
- **PB-5 整份授权快照 + 120s 短租约**：按 revision 原子替换整份授权快照，任何缺口/重连重拉整份；120s 租约绑定 `(OnlineSessionID, revision)`，彻底删除长期离线 `GrantTicket` 准入与撤销列表裁剪风险。
- **PB-6 无外部存量用户，不迁移 + 单主版本闸**：旧确定性身份服务端一次性退役（释放配额、作废授权与凭据、禁旧 ID 重注）；任一端主版本不符在副作用前报 `upgradeRequired`。
- **PB-7 隐私 P0-1 拆两步**：`HARD-P0-1a`（独立卡立即交付终态 PortMapper 单一所有者、删永久 UPnP 回退、Close 封闭迟到 `storeMapping`、Go/Swift 默认关）+ `P0-1b`（离线零 socket/LAN 信标/STUN 随 `MeshRuntime` 进 M2）。
- **PB-8 `c.sock` 不加令牌，源头投影裁剪**：遵循同 OS 用户非信任边界裁定（`BACKLOG.md:106`），在服务端按查看方裁剪投影（目录、信令、打洞、LAN 发现、PTY 元数据、旧缓存），跨账号默认仅中继（D17）。
- **PB-9 单会话初始画面不另弹窗**：创建共享时界面明示「可见当前屏幕 + 共享开始后输出，不含历史 scrollback」；`visibleFromOffset` = 共享开始，初始帧取可见渲染结果，所有续接强制历史下限。
- **PB-10 复用宿主签发 `SessionID`**：所有可被共享的会话均由宿主签发永不复用 ID（带宿主 epoch 前缀）+ `shellGeneration`；删除远端路径调用方自带 SessionID；`shellGeneration` 替换即旧单会话授权终态结束。

---

## 4. 已冻结产品决策总表（D1–D17，用户 2026-12-26 全部拍板）

| # | 决策 | 冻结结论 |
| --- | --- | --- |
| **D1** | 协调服断联处理 | 统一 **120s 授权租约**：断联拒新访问，已连访问 ≤2 分钟内断开；冷启动连不上协调服不开放远端 |
| **D2** | 远程修改 Mac 能力 | **禁止**。能力三档仅 Mac 本机修改（PB-1）；远端紧急手段为断开访问、撤销共享、移除设备、全部登出 |
| **D3** | 查看状态与监控默认 | **默认禁止**；首次 Mac 登录引导一键开启一次，此后静默伴生 |
| **D4** | 能力三档作用域 | **每账号一张表**（新号默认起步）+ **全局总闸**「允许远程访问这台 Mac」 |
| **D5** | 一次允许 / 始终允许 | 允许一次 = 本次逻辑 `AccessID`（同次上线断线重连可续）；始终允许**仅限自己账号已批准设备** |
| **D6** | 无 GUI / 锁屏遇询问 | **立即拒绝**（`interactionUnavailable`，不等 60s）；已「始终允许」的照常放行 |
| **D7** | 下线/撤权后远端 shell | **外部访客开的 → 立即终止**；**自己设备开的 → 留作本机独立工作**（创建时明确告知） |
| **D8** | 单会话可见历史 | **当前可见渲染屏幕 + 共享开始后输出**，不含历史 scrollback；创建时明示，不另弹窗（PB-9） |
| **D9** | 单会话可操作边界 | **主人优先**（访客请求控制、主人随时收回、禁抢占）；单会话访客禁止结束、改名、分屏新建、再共享 |
| **D10** | 可操作安全披露 | 界面明示「可操作 = 拥有该 shell 的完整 OS 用户权限」，不承诺关闭 SFTP 即文件隔离 |
| **D11** | 撤销 / 领取 / 同时数 | 单人撤销后原链接对该账号失效（仅主人可恢复）；领取按账号首次幂等计一次；改名「同时访问数」按逻辑访问计 |
| **D12** | 存量迁移与版本兼容 | 确认**无外部存量用户**：旧确定性身份一次性退役不迁移；任一端主版本不符动作前报 `upgradeRequired`（PB-6） |
| **D13** | 丢最后一台设备恢复 | **复用现行 TOTP 恢复码**（开设备审批前强制开 2FA；恢复走独立显式接口需密码 + 恢复码；普通密码 + TOTP 绝不自动批准设备；无码由服务器管理员重置）；同步修 `handlers_auth.go:160` 原子消费与 `:492-553` 绕过路径 |
| **D14** | 隐私模式与网络发现 | **Relay-Only 显式隐私模式**（禁直连降级）；**端口映射 & 第三方公共 STUN 默认关**（删永久 UPnP 回退），保留协调服自带双端口 STUN（`stun.go` UDP 3478/3479）；「物理 IP 不暴露给非预期第三方」列为 **ACC 发布阻断门**（独立卡 `HARD-P0-5`） |
| **D15** | 云端监控快照 | 实时查看走 `RemoteAccess`；「上传监控快照到服务器」独立开关默认关；共享默认不可读快照；「允许一次」不开启持续上报 |
| **D16** | 延期 / 归属 / 移除 / 历史 / 局域网 | 到期前可延且活跃访问连续、到期或撤销后不复活；账号级领取 + 每设备独立准入；移除服务端即永久退役、离线机下次在线擦除；Mesh 历史按来源存、跨账号隔离、访客默认不存档；局域网默认排除宿主自身接口地址 |
| **D17** | 跨账号共享 IP 隐藏 | **跨账号共享默认仅中继（Relay-Only）**，对方拿不到本机候选地址与主机指纹；同账号自己设备照常直连（开启全局 Relay-Only 时也禁直连） |

### 统一能力表（8 个产品能力组 = 9 个 Wire 能力 ID，自己设备与共享共用）
1. 查看状态与监控（`metrics.live`：实时直连；云端快照上传 `cloudMetricsUpload` 为独立开关）
2. 终端：只看（`terminal.observe`） / 可操作（`terminal.operate`，蕴含同范围只看）
3. 管理会话（`terminal.manage`：创建 / 结束 / 改名，单会话共享禁止）
4. 文件传输（`files.sftp`，独立于 PTY）
5. SSH 到本机（`host.ssh`）
6. 端口转发（`port.forward`，限定端口）
7. 访问本机局域网（`lan.access`，限定网段与端口，默认排除宿主自身地址）
8. 审批 AI 代理（`agent.approve`，阶段 3 P3-04 接入）

每项能力在本机账号表内三档：`允许 / 每次询问 / 禁止`（其中实时监控因自动轮询不可弹窗，仅 `允许 / 禁止`）。默认：全部从保守起步（监控禁止并由首次登录引导开启；SSH 到本机、访问局域网禁止；终端、管理会话、文件传输、端口转发每次询问）。

---

## 5. 与现有基线的衔接与保留

- **P2-09 全部保障保留**（见 [`P2-09-pull-contract.md`](../cards/P2-09-pull-contract.md) ACC 附录）：仅把 `ConnKey` 的账号域替换为纯值可比较的 `ConnScopeKey`（`ScopeLocal(LocalHostID)` | `ScopeMesh(LocalHostID, ServerFingerprint, UserID, OnlineSessionID)`）并随业务携带 `BoundConnectionScope{Key, Dependency}`，直连 SSH 与纯 SSH 跳板在离线与换号时完全连续。
- **`43543ff7`（`NETD-notice-visibility`）衔接**：
  - `NetdNotice` 保持严格只承载本机 daemon 进程健康，不混入 ACC 账号上线状态；
  - 删除 `MeshDaemonController+Authentication.swift:211-225` 的 `isTOTPChallengeError` 字符串兜底及 `:146` 非 TOTP 错误滞留分支，改按 ACC 结构化错误码分流，保留 `isDaemonTransportFailure` 与 `totpChallengeGeneration` 保护；
  - 客户端登录顺序改为 `认证(+TOTP) → Principal → DeviceIdentity → 注册并确认批准 → Online`（不再提前传/缓存 `deviceName`，服务端 `handlers_auth.go` 登录本已独立）；
  - 移除设备影响确认复用 `NetdRestartConfirmationTarget` 的「弹窗打开时不可变捕获 + 提交原子核验 `impactChanged`」模式；
  - M4 解除 `logout()` 中的 `onWillLogoutAccount` 本机封存钩子。
- **P3-04 审批原语预留**：M0 冻结 `ApprovalDelivery`（绑定双方 `OnlineSessionID`）与 `CloseDelivery`，Broker 独占最终决定，同意一次不得升级工作区授权。

---

## 6. 删除清单（分里程碑归零）

- App 切号封存本机数据（`onWillLogoutAccount`、清空本机标签/布局/存档）；本机存档、目录、布局上的账号键；旧同步清理及按设备名隐藏本机节点推断。
- 节点自签策略全套（`SignNodeSelfPolicy`、`VerifyNodeSelfPolicy`、`PolicySignature`、服务端提权拦截、服务端→节点策略回推合并）。
- 网络层 `CloseAll`（`inbound_peer_registry.go:79-82`）、`terminateDisallowedBackends`；远端入口的 `Caller.Local`、空 `hostUserID` 通配、`authorizeManage = authorizeView`、`connsvc` 两处 `Caller{Local:true}` 默认构造；远端路径调用方自带 SessionID。
- netd 全局可变 `session`、逐项 `Logout` 清理、动态 `connsvc_hooks.current()`、全局 `AdvanceAccount` / `switchAccount`、原生 Mesh 无所有者票据；`isTOTPChallengeError` 字符串兜底。
- 确定性机器 ID 派生节点 ID（`netd/state.go:192-196`、`mobile/mesh_engine.go:263-274`）、服务端 `deduplicateOwnerNodes*` / `replacedApprovedMachine` / machineID 换钥例外 / 按主机名删节点。
- 长期离线 `GrantTicket` 准入、撤销表裁剪依赖、单节点单 Grant 合并投影、流级 `MaxSessions` 产品配额、永久 UPnP 映射回退（`portmapper.go:634-648`）。
- 废弃分支 `refactor/account-seal-approvals`。

---

## 7. 修订后的里程碑与并行波次（冻结）

| 里程碑 | 完整交付 | 关键依赖与说明 |
| --- | --- | --- |
| **波次 0（立即可并行）** | `HARD-P0-1a`（PortMapper 单写者 + 删永久 UPnP + 默认关）与 `HARD-P1-1`（远端 OSC 52 / 终端查询隐私默认） | 零 ACC 依赖，不与 P2-08e / 终端卡冲突 |
| **M0 契约冻结** | A/B/C/D 规范定稿 → E 主接口 `ACC-00-interface.md`（Codex `APPROVE_FOR_M0`）→ F Go wire+golden / G Swift wire / H 确认与移除原型（用户审批）+ `HARD-P0-5`（`EgressPurpose`） | M0 只新增类型与 golden，主版本常量推迟到 M1-I 提升 |
| **M1 宿主与远端准入** | `LocalHost` + 内存态 `MembershipSupervisor` 骨架（独占 `OnlineSessionID`）+ `RemoteAccess`（PB-4 原语）+ `RequestAccess` 独立协议 + 最小可用 Mac 确认界面 + 能力三档 + `ACC-01-C`（P0-3 环境白名单）+ Broker/Hook/ResumeScheduler 前移至 LocalHost + 删 `CloseAll` 与自签策略 | 严格按 **`P2-08 → ACC M1 → P3-00a`**；M1-I 装配时提升本机 3.0 / 对端 2.0 协议主版本 |
| **M2 身份、在线与授权快照** | 持久化身份库、`desiredOnline` 原子提交、`MeshRuntime`（含 P0-1b 离线零探测/socket）、服务端随机设备注册与永久退役、整份授权快照 + 120s 租约、**`AccessDirectory` 多授权服务端投影（P1-04 提前至此）**；独立子卡 **`M2-R` Relay-Only 隐私模式**（清旧候选、`relay_wake`、跨账号默认中继 D17） | `M2-R` 完成后才公开隐私模式入口 |
| **M3 连接作用域** | `ConnectionScope`（本机长期池 + Mesh 作用域）、全路径依赖绑定、定向 provider 与 OpenSSH 同步迁移、保留 P2-09 全部保障及 P0-2 回归门 | 直连 SSH 与纯 SSH 跳板换号/下线完全连续 |
| **M4 本机数据与完整界面** | 本机存档/目录/布局去账号键、解除 `logout()` 封存、授权与监控引导、菜单栏远程访问常驻指示、离开与移除影响确认（不可变目标模式）、网络投影按 `OnlineSessionID` 整体替换 | 保留 `TerminalCheckpointAuthority`、`staleWrite`、终态保存、shellGeneration |
| **M5 共享补全与账号安全** | 单会话与整机共享管理（领取/延长/配额/单人撤销封禁 `ShareRecipient`）、二维码、在线名单与一键断开、访问记录、设备管理、新设备审批安全闭环、TOTP 恢复码原子消费与防绕过（D13）、Logout All（含 UDP Relay / Watch / APNs） | 须通过 `HARD-P0-5` 物理 IP 发布阻断门与 [`ACC-00-interface.md`](../cards/ACC-00-interface.md) §6.2 全量 26 项确定性验收矩阵 |
| **M6 进程拆分（阶段 3）** | 直装版将已验证的 `MeshRuntime` 拆入独立受限 `meshd` 进程；MAS / iOS 复用同一进程内实现 | 不作为 M1–M5 前置条件 |

M1–M3 中间提交仅用于内部集成验证，不作为满足全部 ACC 安全承诺的对外版本。每个新界面须先出原型审批后再接线；每张子卡文件独占，完成后必过 Codex 对抗审查与双轨门禁。
