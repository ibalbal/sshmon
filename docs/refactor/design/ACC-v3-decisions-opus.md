# ACC v3 · 关键决策清单与 M0 开工方案（Lead Architect · Opus）

- 日期：2026-12-26；基线 HEAD `c6db4e22`；只读评估，未改源码。
- 输入：`design/mesh-membership.md`（v3 草案）、`dispatch/ACC-v3-design-codex.last.md`（Codex 6.3，`REVISE_BEFORE_SPLIT`，16 P0 / 7 P1）、`design/isolation-privacy-audit-20261225.md`、`AGENTS.md` 设计纪律 #1–#8、`TASKS.md`、`BACKLOG.md`。
- 对齐复核：`dispatch/ACC-v3-opus-vs-codex.md`（提示词）→ `dispatch/ACC-v3-opus-vs-codex.last.md`（Codex 结论，见 §3 末尾）。

**一句话结论**：v3 的产品前提全部保留；全盘采纳 Codex 的三条所有权结论（设备身份 ≠ 上线身份；LocalHost 持工作、RemoteAccess 持可撤销操作；服务端持授权真相、宿主在有限期限内执行）。16 个 P0 中 7 个原文采纳，9 个采纳目标但用更少的状态 / 协议实现（§3 的 PB-1…PB-10），其中 **PB-1（删除节点自签策略）** 与 **PB-2（上线状态不落盘）** 能让两整类问题消失。Codex 对齐复核：8 条 AGREE / 有条件 AGREE，PB-3、PB-4 两条 DISAGREE 已按其反例原样修正，无剩余分歧。用户拍板 §1 的 9 个 🔴 项（D1、D2、D3、D7、D8、D9、D12、D14、D17）后即可冻结 M0。

---

## 1. ACC 关键决策清单（给用户，2 分钟）

> 🔴 = 会改接口 / 存储 / 授权状态机，**M0 冻结前必须拍板**；🟡 = 不表态即按推荐执行。括号内为 Codex 决策编号。

| # | 级 | 决策 | **推荐选项** | 一句话理由 |
| --- | --- | --- | --- | --- |
| D1 | 🔴 | Mac 连不上协调服务器时，远端还能不能用？（17） | **新访问一律拒绝；已连着的在 ≤2 分钟内断开**（授权租约 120 秒） | 断联的 Mac 无法得知「刚被撤销」，安全与离线可用只能二选一，选安全 |
| D2 | 🔴 | 能否从 iPhone / 其他设备远程修改这台 Mac 的能力设置？（新增） | **不能。能力只在这台 Mac 上改**；远程只能断开、撤销共享、移除设备、全部登出 | 一份策略只一个主人，可删掉整套「策略签名 + 防回滚」机制（PB-1） |
| D3 | 🔴 | 「查看状态与监控」默认值（1） | **默认禁止**，在 Mac 上登录时引导开启一次 | 与隐私审计一致；自动轮询不能弹窗，「每次询问」等于禁止 |
| D4 | 🟡 | 能力三档的作用域（2） | **每个账号一张表**（新账号从默认开始）+ 一个全局总闸「允许远程访问这台 Mac」 | 换号不把 A 开放的权限带给 B |
| D5 | 🟡 | 「允许这一次」「始终允许这台设备」（3、4） | 一次 = 本次访问（同一次上线内断线重连可续）；始终允许 **只给自己账号已批准的设备** | 不每条流弹窗，也不让确认跨共享扩张 |
| D6 | 🟡 | 锁屏、App 未运行、无界面时遇到「每次询问」（5） | **立即拒绝**（不等 60 秒）；已「始终允许」的照常 | 无人确认时绝不放行，客户端也不空等 |
| D7 | 🔴 | Mac 下线 / 撤销后，远端开的 shell 怎么办？（6、7） | **访客开的 → 立即结束**；**自己设备开的 → 留作本机工作**（创建时告知） | 访客工作依赖本次授权；自己的工作要跨设备连续 |
| D8 | 🔴 | 单会话共享：对方能看到多少？（8） | **当前屏幕 + 共享开始后的输出，不含历史 scrollback**；创建共享时明示，不另弹确认 | 防历史泄露，又不让 TUI 程序开屏一片空白（PB-9） |
| D9 | 🔴 | 单会话共享「可操作」的规则（9、10） | **主人优先**：访客请求控制、主人随时收回；访客**不能**结束、改名、分屏新建、再共享 | 共享的是一个会话，不是这台 Mac |
| D10 | 🟡 | 「可操作」的安全承诺（11） | 界面明示「可操作 = 拥有这个 shell 的系统权限」，**不承诺文件隔离** | 关闭 SFTP 挡不住 shell 里 `cat`，不做虚假承诺 |
| D11 | 🟡 | 撤销某人 / 领取次数 / 同时数（13–15） | 撤销后**原链接对此人失效**，主人可恢复；领取按账号首次计一次；「同时会话数」改名「同时访问数」，按逻辑访问计 | 符合用户对「撤销」的直觉，配额口径唯一 |
| D12 | 🔴 | 现有设备身份迁移与新旧版本兼容（20） | **不迁移、不做兼容矩阵**：旧确定性身份一次性退役，重新登录得新随机身份并重新审批；任一端协议主版本不符 → 动作前提示升级 | 仓库尚无已发布版本（`BACKLOG.md:87`），迁移代码零收益（PB-6）。**请确认确无外部用户持有共享** |
| D13 | 🟡 | 开启「新设备需要我批准」后，最后一台设备丢了（22） | 开启时生成**一次性恢复码**；无恢复码只能由服务器管理员重置 | 普通登录不能自动批准自己，否则审批形同虚设 |
| D14 | 🔴 | 隐私模式与物理 IP（18、19，隐私 P0-5） | **Relay-Only 做成显式隐私模式**（允许中继、禁止任何直连降级）；端口映射、公共 STUN **默认关**并分别开启，删除永久映射；**「物理 IP 不暴露给非预期第三方」列为 ACC 发布阻断门**（独立卡实现，不阻塞 M1 开工） | 与隐私审计一致；路由器被改是用户最可感知的伤害 |
| D15 | 🟡 | 云端监控快照（Watch / 告警 / 离线查看）（P0-14） | 实时查看走 RemoteAccess；「上传监控到服务器」**独立开关默认关**；共享接收方默认不能读快照；「允许一次」不打开持续上报 | 现有上传路径绕过了 Mac 上的授权 |
| D16 | 🟡 | 共享延期 / 接收归属 / 远端移除 / 历史（16、21、23、24） | 到期前可延、活跃访问连续，到期后需新共享；共享按账号领取、每台设备单独取得本次访问；移除设备服务端立即永久退役，Mac 下次在线时擦除；Mesh 历史按来源存、跨账号隔离、访客默认不存档 | 均为 Codex 推荐，无更简方案 |
| D17 | 🔴 | 跨账号共享是否向对方暴露本机 IP？（Codex 复核 PB-8 新增） | **跨账号默认仅中继**：对方拿不到本机候选地址与主机指纹；同账号自己的设备照常直连（Relay-Only 模式下也禁直连） | 承诺「不向外人暴露地址」就必须禁跨账号直连，否则打洞信令即泄露 |

**需要用户本人确认的事实**：D12「无外部存量用户」。若有，D12 改为 Codex 方案（经验证的原位迁移），M2 增加一张迁移子卡。

---

## 2. Codex P0 / P1 逐条裁定

| 编号 | 裁定 | M0 冻结什么 | 落地 |
| --- | --- | --- | --- |
| P0-01 A→B→A 复活旧授权 | **采纳**身份分层与「应恢复 / 绝不复活」表（原文）；**简化**：PB-2、PB-3、PB-10 | `LocalHostID / ServerIdentity / MeshPrincipal / DeviceIdentity / OnlineSessionID / AccessID` 六个类型与构造规则 | M1 起 |
| P0-02 单会话共享 vs guest 归属 | **采纳原文**（工作归属与访问授权拆分、单会话能力上限、会话结束即终态）+ PB-10 | 工作归属四类表；单会话能力白名单 | M1 宿主 / M5 产品 |
| P0-03 只看 ≠ observer、历史泄露 | **采纳原文**（attachment 不可扩张权限集、仲裁只在有权者之间、`visibleFromOffset`、OS 权限披露）+ PB-9 | 操作 × 角色矩阵 | M1 |
| P0-04 能力表不全、策略签名可扩权 | **采纳**入口矩阵、交集公式、Hello 与授权拆分、受限视图、注册与策略分开；**反对**「给签名加 policyRevision」→ PB-1 直接删除 | 全流类型入口矩阵（含 PingDiag / PeerHello / 监控卸载），无默认放行 | M1 |
| P0-05 可续接后端跨授权复用 | **采纳**恢复必须属于同一访问 + 同一已验证目标、`resumeUnavailable`、LAN 默认排除宿主自身地址、保留 DNS 解析后检查；**简化** BackendKey → PB-3 | BackendKey、目标规范化规则 | M1（ACC-01-E） |
| P0-06 离线票据无法立即撤销 | **采纳**服务端权威、Connecting 期间入口封闭、撤销列表不担安全责任、「宿主撤权提交 / 服务端收到撤销」两个时间点；**简化**同步协议 → PB-5 | 授权快照 + 租约 wire；撤销 UI 两态文案 | M2 |
| P0-07 撤销后凭原码重领 | **采纳原文**（`ShareRecipient` 状态机，同账号重领幂等） | 服务端事务语义 | M5 |
| P0-08 副作用提交边界、`CloseAll` | **采纳** `CloseAll` 分类表、接口分型、删除 `Caller.Local` / 空 `hostUserID` 通配 / 两处默认 `Caller{Local:true}`；**简化**五个动词 → PB-4 | `Access.Run / Close` 不变量；本机工作接口与远端受限接口两个类型 | M1 |
| P0-09 移除设备 / 新设备审批 / 机器继承 | **采纳原文**；身份部分（随机身份、`Removed` 终态、永久退役记录、删 `deduplicateOwnerNodes*` / `replacedApprovedMachine`）进 M2，审批安全（待批准设备最小权限、敏感操作需可信设备）进 M5 | DeviceIdentity 状态机；`deviceRemoved` 本地处理表 | M2 / M5 |
| P0-10 Logout All 通道 | **采纳原文**（复用 TokenVersion，覆盖 UDP Relay / Watch / APNs，与 refresh 同一序列化边界） | 服务端认证会话所有者 | M5 |
| P0-11 身份库与上线跨崩溃单写者 | **采纳**单一 MembershipSupervisor、iOS Keychain 仅作存储后端；**简化**恢复表 → PB-2 | 落盘 schema 与幂等待办 | M2 |
| P0-12 未登录探测 / 永久 UPnP | **采纳**目标与 Broker / Hook / ResumeScheduler 先移到 LocalHost（M1）；**拆分**交付 → PB-7 | Offline 允许创建的 socket 清单 | P0-1a 先行 / M2 |
| P0-13 远端 PTY 环境白名单 | **采纳原文**，并入 M1（ACC-01-C），撤销原独立 P0-3 卡 | `RemoteTerminalOptions` 类型 | M1 首发 |
| P0-14 Relay-Only 与监控旁路 | **采纳** `privacyMode + revision` 事务（清服务端旧候选）、独立 `relay_wake`、监控三分、隐私承诺五条文案；**简化**本机控制面一行 → PB-8 | PrivacyMode wire、按查看方投影字段表 | M2-R |
| P0-15 P2-09 去账号键 + 网络依赖 | **采纳原文**（`ConnectionScope`、全路径依赖判定、P2-09 保障清单全部保留） | `ConnectionScope` 类型 | M3 |
| P0-16 P3-04 审批投递 | **采纳目标**；M0 只冻结最小原语：投递是宿主 OnlineSession 的子对象、带双方上线绑定、`CloseDelivery`、同意一次不升级为工作区授权。完整结构交 P3-00 | 三条原语 | P3-04 |
| P1-01 60 秒确认 vs 超时 | **采纳** `RequestAccess → Pending → Allowed(accessID)` 独立流程、首次请求起算、无界面立即 `interactionUnavailable`、后台动作不弹窗；去重键按 PB-3 简化 | 请求状态机与错误码 | M1 |
| P1-02 MaxSessions 三种含义 | **采纳**四个独立概念（领取次数 / 同时访问数 / 托管工作数 / 技术上限） | 字段与所有者 | M1 / M5 |
| P1-03 延期无效 | **采纳**，并入 PB-5（租约只管在线认证，`Share.expiresAt` 是产品期限，撤销终态不可被延期覆盖） | — | M5 |
| P1-04 单节点单 Grant | **采纳原文**（`PeerDirectory` 与 `AccessDirectory` 分开，业务显式选授权来源） | 目录 wire | M1 / M5 |
| P1-05 身份主键 / 迁移 / 删除预检 | **采纳简化** `ServerIdentity = 受信服务器公钥指纹`（URL 只定位，同 URL 换钥不复用）、`MeshPrincipal = ServerIdentity + 不可变 userID`、设备名属于设备记录、带版本的移除预检与 `impactChanged`；**反对**存量迁移 → PB-6 | 身份库主键 | M2 / M5 |
| P1-06 Swift 目录 / 存档 / 凭据迁移 | **采纳原文**（保留 `TerminalCheckpointAuthority`、`staleWrite`、终态保存、shellGeneration） | — | M4 |
| P1-07 里程碑死锁 | **采纳**修订路线：M1 先建可关闭访问根（禁止用 userID / NodeID 代替）、确认界面提前到 M1、Relay-Only 为 M2-R、M1–M3 中间版本不对外发布 | 里程碑表 | — |
| P2 表 | **全部采纳** | 访问记录禁记内容 / 凭据；确认弹窗用已验证主体名 | 各里程碑 |

---

## 3. 简化与反对（PB-1 … PB-10）

每条都按纪律 #2（状态只留一份）、#3（只防真实信任边界）、#4（作废结构化）论证，并交 Codex 做了一次对齐复核。

| PB | 针对 | Opus 方案 | 消失的问题类 |
| --- | --- | --- | --- |
| **PB-1** | P0-04 | **删除节点自签策略**：`SignNodeSelfPolicy / VerifyNodeSelfPolicy`（`mesh/proto/models.go:327-417`）、服务端提权拦截（`mesh/server/handlers_nodes.go:655-699`）、服务端→节点策略回推合并（`mesh/netd/daemon.go:3557-3611`）、`PolicySignature`。自己设备能力 = 宿主本机偏好，RemoteAccess 独占；服务端只存宿主发布的无签名展示投影。共享 / Grant 仍以服务端为权威。 | 现状一份策略两个写入者（本机 + 服务端远程收紧），签名、±10 分钟窗口、待加的 revision 都是为两写入者打的补丁；一方独占后「旧策略覆盖新策略」「签名覆盖字段不全」整类消失 |
| **PB-2** | P0-11 | **OnlineSession 只在内存，永不落盘**。落盘仅：身份库（`Provisioning → Registered → Removing → Removed`）、凭据、`desiredOnline(principalRef)`、带 operationID 的幂等待办（register / remove / revokeRefresh）。启动永远 Offline，需要时全新 Connecting → 新 OnlineSessionID。 | LocalHost = netd 进程，崩溃时内存中所有远端状态随之消失，不存在可复活的旧根；Codex 恢复表中 Connecting / GoingOffline / 换号中途三行整类消失 |
| **PB-3**（经 Codex 修正） | P0-01/05、P1-01 | **键按所有者，不复制所有者属性**：AccessID 绑定**逻辑对端访问**（宿主本次上线 + 已验证对端设备及其本次上线 + 一个授权来源），**不绑定物理连接**：Relay 升级直连、Wi-Fi 切蜂窝时物理连接可替换，重新验证双方上线身份与授权后续接（`resumable_client.go:27-28,291-309`、`resumable_leg.go:39-50`）。AccessID 随 OnlineSession 关闭、撤销或授权失效而关闭。`BackendKey = AccessID + StreamKind + 规范化已验证目标 + BackendID`。ptyhost 的远端租约 / 关闭裁定 / 附着是 AccessID 的子对象，关闭即丢弃。OnlineSessionID 只出现在比 OnlineSession 对象活得更久的地方（服务端租约、审批投递、事件投影域）。 | 各键里重复 OnlineSessionID / GrantID / 对端身份 = 多份状态，各自可能不一致 |
| **PB-4**（经 Codex 修正） | P0-08 | **冻结不变量 + 最小原语**：`Access.Run(ctx, fn)` 给 fn 一个句柄，只有两种动作：`Commit(step)` 在共享闸下执行不可逆的短步骤（进程启动、PTY 写入），闸已封则返回 `accessRevoked`；`Own(res)` 在同一把锁下登记资源，**闸已封则立即关闭该资源并返回 `accessRevoked`**（迟到资源当场回收）。`Access.Close()`：取独占闸置 sealed（等待在途 Commit 结束）→ 取消 ctx → 锁外关闭已登记资源 → 等待在途 Run 返回。登记、提交与关闸互斥串行，仅计在途数量不够（反例：`sftp.go:148-168`、`create.go:74-105` Close 遍历后迟到登记遗留活后端）。不变量：Close 返回后零新副作用、零存活资源；已交给 OS / 网络的不追回。 | 五个动词各有调用顺序约束，调用方会漏；「关闭所有者即全部终止」由所有者一处保证 |
| **PB-5** | P0-06、P1-03 | **整份快照替换 + 短授权租约**：宿主按 revision 原子替换整份授权快照，任何缺口 / 乱序 / 重连都重拉整份；服务端经信令续约（建议 120 秒，对应 D1）；撤销 = 推新快照 + 停止续约。删除长期离线 GrantTicket 准入。 | 有序增量订阅的缺口检测与重放；撤销列表 1024 / 4096 裁剪问题 |
| **PB-6** | P1-05、§6.3C | **不迁移、单一主版本闸**（依据 `BACKLOG.md:87`「无已发布版本」，待 D12 确认） | 迁移代码、按组合的降级矩阵 |
| **PB-7** | 隐私 P0-1 | **拆 P0-1a 独立卡先行**：PortMapper 单一所有者、有限租约、删永久 UPnP 回退（`portmapper.go:634-648`）、Close 封闭迟到 `storeMapping`（`portmapper_status.go:65-82`）、Go + Swift 默认 `EnablePortMap / PublicSTUN = false`。这些都是终态，M2 不重做；**P0-1b**（离线零 socket / LAN 信标 / STUN）随 MeshRuntime 进 M2。不加「未登录则跳过」分支。 | 最可感知的伤害（改路由器）不必等 M2 |
| **PB-8** | 隐私 P0-4 / Codex P0-14 本机控制面 | 同 OS 用户不是信任边界（`BACKLOG.md:106` 用户裁定）。**不给 `c.sock` 加令牌**，在源头修：服务端按查看方投影，B 的 netd 在跨账号 / Relay-Only 下根本收不到 A 的候选地址与主机指纹。把主机登录进账号 = 信任它持有账号令牌，写入产品披露。 | 同用户本机防护（无安全收益的协议） |
| **PB-9** | P0-03 | 单会话「当前画面」不另弹确认：创建共享时明示；`visibleFromOffset` = 共享开始；初始帧只含当前渲染屏幕。 | 一次多余的交互与一个确认状态 |
| **PB-10** | P0-02 | **不新增 SessionIncarnationID**：远端可达会话一律用宿主签发、永不复用的 ID（`mesh/ptyhost/host.go:136-140`，带宿主 epoch 前缀）+ shellGeneration；删除远端路径的调用方自带 SessionID。 | 一个与现有 ID 并存的新身份 |

### Codex 对齐复核结论（`dispatch/ACC-v3-opus-vs-codex.last.md`）

| PB | Codex | 处理 |
| --- | --- | --- |
| PB-1 | AGREE，撤回 `policyRevision` 要求 | 附加条件采纳：保留注册持钥证明；展示投影不承担任何授权（含监控快照上传与读取，见 D15） |
| PB-2 | AGREE-WITH-CONDITION | 采纳：`desiredOnline` 原子提交，登出 / 换号提交后崩溃不得重选旧账号；换号崩溃、迟到刷新隔离、refresh 轮换恢复仍列验收 |
| PB-3 | DISAGREE（AccessID 不能随物理连接关闭） | **全盘采纳**，已改为绑定逻辑对端访问（上表） |
| PB-4 | DISAGREE（仅在途计数不能防迟到登记） | **全盘采纳**，已改为登记 / 提交与关闸互斥、迟到资源立即回收（上表） |
| PB-5 | AGREE-WITH-CONDITION | 采纳：租约绑定 OnlineSession + 授权 revision，旧续约迟到不能延长已撤销快照；120 秒交用户（D1）；撤销两态展示；延期不复活终态工作 |
| PB-6 | AGREE-WITH-CONDITION | 采纳：用户确认后一次性退役旧身份，同步释放配额、作废旧授权与凭据、禁止旧身份重新注册；单一主版本闸保留各方向不兼容验收（新客户端 → 旧服务端须在副作用前失败） |
| PB-7 | AGREE | 附加条件采纳：Close 等待在途映射并删除迟到成功的映射；默认值覆盖缺字段解码与旧偏好 |
| PB-8 | AGREE-WITH-CONDITION | 采纳：源头约束覆盖目录、信令、打洞、LAN 发现、PTY 元数据、旧缓存；跨账号若承诺隐藏地址则必须禁止跨账号直连 → 新增 D17；令牌披露不替代 Relay-Only 保证 |
| PB-9 | AGREE | 附加条件采纳：初始帧取可见渲染结果，快照与增量用同一偏移边界，所有续接执行历史下限 |
| PB-10 | AGREE | 附加条件采纳：所有可被共享的本机会话也须宿主签发 ID；shellGeneration 替换即旧授权终止，不跟随新 shell |

总体 `REVISE` 的两项（PB-3、PB-4）均按 Codex 反例原样修正，已无分歧，因此**不再开第二轮 Codex**，修正后的 PB-3 / PB-4 随 ACC-00-E 主接口卡一并接受 Codex 冻结审查。

---

## 4. 隔离审计条目归属

| 条目 | 归属 | 说明 |
| --- | --- | --- |
| P0-1 离线探测 / 端口映射 | **P0-1a 独立卡（立即可派）+ ACC M2（P0-1b）** | PB-7；P0-1b 依赖 M1 先把 Broker / Hook / ResumeScheduler 移到 LocalHost（`daemon_startup.go:242-246`、`agent_broker_control.go:394-425`） |
| P0-2 OpenSSH 委派 / SetEnv | ✅ **已完成**（`63ea8664`、`45331189`、`b2e762f5`） | ACC 只在 M3 连接作用域迁移中把其真实 `ssh -G` 与 ControlMaster 用例列为回归门；`BACKLOG.md:319` 状态需同步为已完成 |
| P0-3 PEER_PTY 环境白名单 | **ACC-01-C**（撤销原独立卡） | `RemoteTerminalOptions` 在 ACC-00-E 冻结；文件集独立，M1 首批派发 |
| P0-4 控制面泄露 | **拆三份**：随机设备身份 → M2；能力显式同意（监控默认禁止，D3）→ M1 能力表 + M2 服务端投影；Relay-Only → **M2-R** | wire 在 M0 冻结；`c.sock` 按 PB-8 不处理 |
| P0-5 TUN 绕过 / 出站策略 | **独立卡 EGRESS**；ACC 只消费 M0 冻结的 `EgressPurpose` | 与 M2 共享 `conn_preferences.go` 等接线文件，串行交接，禁止两处各写 `refreshMeshBypass()`；是否阻断发布见 D14 |
| P1-1 OSC 52 / 终端查询应答 | **独立 Swift 卡（立即可派）** | 零 ACC 依赖；远端默认 `osc52Policy` 改为确认或阻断，查询应答策略集中收口 |
| P1-2 ReverseHookTunnel | P3-03 / P3-04（不变） | — |

---

## 5. M0 契约冻结与并行开工方案

### 5.1 角色

| 角色 | 负责 |
| --- | --- |
| **Claude Opus 5.5 High** | 写全部契约与规范文档、拆卡、亲读每份交付 diff（纪律 #8） |
| **Codex 6.3（gpt-6.3-astra, high, read-only）** | 每份契约 / 交付的对抗审查；提示词原文带「请少用点额度，输出、思考和质量不变。」，只喂 diff 或文件清单，`-o *.last.md` |
| **Gemini Neon（agy）** | 实现：Go wire、Swift wire、原型、加固卡；按卡独占文件，`workspace: share` 并行 |

### 5.2 波次

```mermaid
flowchart LR
  U["用户拍板 §1 🔴 项"] --> A & B & C & D
  subgraph W0["波次 0 · 立即（不依赖 ACC，与 P2-08 收尾并行）"]
    H1["HARD-P0-1a 端口映射（Neon·Go）"]
    H2["HARD-P1-1 终端隐私默认（Neon·Swift）"]
  end
  subgraph W1["波次 1 · 规范收敛（Opus，按文件并行）"]
    A["ACC-00-A PLAN / TASKS"]
    B["ACC-00-B P2-00 终端契约"]
    C["ACC-00-C P2-09 / P2-11"]
    D["ACC-00-D mesh-membership v4 + 审计 §5"]
  end
  A & B & C & D --> R1["Codex 合审 A–D"]
  R1 --> E["波次 2 · ACC-00-E 主接口卡（Opus）"]
  E --> R2["Codex APPROVE_FOR_M0 = 契约冻结"]
  R2 --> F & G & EG
  U --> Hp
  subgraph W3["波次 3 · 并行实现（Neon）"]
    F["ACC-00-F Go wire + golden"]
    G["ACC-00-G Swift wire"]
    Hp["ACC-00-H 确认 / 离线 / 撤销 / 移除原型"]
    EG["HARD-P0-5 EGRESS"]
  end
  F & G --> M1["M1 首批：ACC-01-A / B / C / H"]
```

### 5.3 子卡与独占文件

| 卡 | 执行 | 独占文件 | 完成标准 |
| --- | --- | --- | --- |
| HARD-P0-1a | Neon | `mesh/netd/portmapper*.go`、`mesh/netd/state.go` 默认值段、`Core/Mesh/MeshDaemonModels.swift` | 删除永久映射回退；Close 后零迟到映射；Go / Swift 默认与缺字段解码均为关；真实网络证据 + Codex 审查 |
| HARD-P1-1 | Neon | `Packages/SSHMonKit/.../Terminal/TerminalAppearanceStore.swift`、`TerminalSessionEventHandler.swift`、SwiftTerm 对应应答点 | 远端 OSC 52 写入默认不放行；查询应答一处收口；SwiftTerm / SSHMonKit 测试 |
| ACC-00-A | Opus | `docs/refactor/PLAN.md`、`TASKS.md` | 删除「账号拥有本机工作」、统一审批 Broker 描述、登记 ACC 与 P3-04 依赖、拆入 HARD 卡 |
| ACC-00-B | Opus | `cards/P2-00-interface.md` | 去掉本机存档需登录 / 登出删存档；工作归属与访问来源拆分；保留终态、控制权、尺寸、存档状态机 |
| ACC-00-C | Opus | `cards/P2-09-pull-contract.md`、`cards/P2-11-interface.md` | 账号域 → `ConnectionScope`；单一主版本闸（PB-6）；保留两个提交边界与定向供材 |
| ACC-00-D | Opus | `design/mesh-membership.md`、`design/isolation-privacy-audit-20261225.md` §5 | 写入 §1 拍板结果、PB-1…10、修订里程碑、删除清单；审计归属按 §4 |
| ACC-00-E | Opus | 新 `cards/ACC-00-interface.md` | 唯一接口：身份与落盘 schema、授权协议（`VerifiedPeer / AccessSubject / ResourceRef / CapabilitySet / AccessRequest / BackendKey / Share / ShareRecipient`）、wire 与错误码（Codex §6.3C 18 个）、PrivacyMode / EgressPurpose、P2-09 / 存档 / P3-04 原语、§6.6 验收矩阵；附规范 JSON 示例 |
| ACC-00-F | Neon | `mesh/proto/**`、新 `mesh/conn/testdata/contract/acc/**` | 新类型与主版本号；golden 由本卡独占产出；删除 `SignNodeSelfPolicy / VerifyNodeSelfPolicy / PolicySignature`（PB-1 的 proto 部分），调用方编译错误由 M1 卡消化前不得合入主干 → **与 ACC-01-D/I 同批次验收** |
| ACC-00-G | Neon | 新 `Core/RemoteAccess/Contract/**` 与测试 | 只读 F 的 golden；对齐类型、错误、投影；不复制服务端裁定 |
| ACC-00-H | Neon | 新 `docs/refactor/design/remote-access/**`、App 原型目录 | 确认弹窗、无界面拒绝、撤销两态、移除影响预检、远程访问指示；按 apple-design 五维自查 Critical / High = 0；用户审批后才可接线 |
| HARD-P0-5 | Neon | `mesh/conn/bypass/**`、`mesh/connsvc/preferences.go`、`mesh/netd/conn_preferences.go` | 按 `EgressPurpose` 实现策略、严格失败模式、公共 DNS 同意；与 M2 串行交接接线文件 |

**说明**：ACC-00-F 中「删除旧符号」若当场删会让 `mesh/netd` 编译失败，因此 F 只新增 ACC 类型与 golden，旧符号删除放进 ACC-01-D / ACC-01-I（与最后一个调用方迁移同批），符合「新建 → 迁移 → 删除」三步，不留并存开关进入 M2。

### 5.4 M0 验收（终点线）

1. §1 全部 🔴 项有用户结论，写入 ACC-00-D。
2. PLAN / TASKS / P2-00 / P2-09 / P2-11 / mesh-membership 无互相矛盾的表述（Codex 合审 A–D 给出 PASS）。
3. `ACC-00-interface.md` 获 Codex `APPROVE_FOR_M0`，Opus 逐段读过。
4. F / G：跨语言 golden 一致；`./scripts/test-all.sh` direct 与 mas 双轨 **PASS**（summary 路径写入结果文件）。
5. H：原型获用户审批。
6. 波次 0 两张 HARD 卡各自 Codex APPROVE + 双轨 PASS。

### 5.5 M1 首批预告（契约冻结后立即派发）

按 Codex §6.5 的文件划分不变：**首批并行** ACC-01-A（新 `mesh/remoteaccess/**`，内含 PB-4 原语）、ACC-01-B（`mesh/ptyhost/**` 排除环境文件）、ACC-01-C（环境白名单）、ACC-01-H（Swift 确认闭环，依赖 H 审批）；**第二批** D（入站分派）、E（文件与隧道后端）、F（本机调用方 + Broker 前移）、G（对端访问协议）；**最后** I（装配，独占 `daemon.go / daemon_startup.go / connsvc_hooks.go`，并执行旧符号总删除检查）。

---

## 6. 风险与未决

- **D1 的代价**：协调服务器宕机期间，即使 iPhone 与 Mac 在同一局域网，也不能新建远端访问。若用户不接受，替代方案是「自己设备允许离线宽限 N 分钟」，代价是被移除的失窃设备在宽限内仍可用。
- **D12 的前提**：若存在外部用户，PB-6 作废，M2 增加迁移子卡。
- **PB-1 的产品后果**：iPhone 上不能再远程关闭 Mac 的终端权限，只能「断开」或「移除设备」。见 D2。
- **ACC-00-D 的目录归属**：`docs/refactor/design/**` 在 GEMINI.md 中归 agy；mesh-membership.md 历来由 Claude 起草，ACC-00-D 由 Opus 执行需 coordinator 确认。
