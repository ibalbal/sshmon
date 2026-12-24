# AirTTY 本机所有权与 Mesh 入网架构审查

**结论：修改后采纳 Claude 的所有权方向，重新设计生命周期边界。推荐采用方案 C，直装版最终拆出独立 meshd，MAS/iOS 共用相同的进程内实现。**

草案找到了根因，但尚未解决跨所有者的权限撤销、持久化一致性和远程执行的归属问题。**当前版本不建议直接派发 M1/M2/L1。**

本次基于 `a9bed9f7` 工作区只读审查。先独立推导架构，再阅读草案及两轮记录。第二轮记录实际位于指定目录的 `scratchpad/account-cards-last.md`。未修改文件，未运行测试。

## 一、从零开始，什么是最好的架构

### 1. 产品模型

AirTTY 应当是一个可以独立工作的本机工作台，Mesh 是用户授权其他设备访问这个工作台的方式。

需要独立建模四件事：

| 维度 | 回答的问题 | 生命周期 |
|---|---|---|
| 工作所有权 | 谁负责保存和继续这项工作 | 本机用户、执行节点 |
| 执行位置 | 进程实际上在哪里运行 | PTY、Agent、Bot 所在宿主 |
| 网络依赖 | 继续执行是否需要某次入网 | 本机、特定 Membership |
| 访问授权 | 哪个设备现在可以看、操作、审批 | Membership、设备、共享授权 |

例如，iPhone 附着 Mac 已有的 Claude 会话，手机拥有访问权，Mac 拥有工作；服务器上的长期 Bot 属于服务器执行宿主，Mac 离网只失去管理入口。

**核心不变量：撤销访问权不会销毁独立存在的工作；依赖该访问权才能存在的工作随之终止。**

### 2. 三种架构比较

| | A．进程内 Membership | B．独立 meshd | C．本机宿主＋可撤销访问接口＋独立网络运行时 |
|---|---|---|---|
| 生命周期 | 对象树、context | 进程退出回收网络资源 | 进程回收＋宿主统一撤销访问 |
| 权限隔离 | 依靠代码边界 | 可配置独立沙箱 | 沙箱＋宿主只暴露受限操作 |
| 故障隔离 | 网络 panic 可拖垮本机 | 网络崩溃不影响本机 | 网络、本机控制、PTY 分别恢复 |
| 可测试性 | 单测容易，资源逃逸难发现 | 可真实杀进程，IPC 测试较多 | 同一状态机跑进程内和跨进程契约测试 |
| 主要失败模式 | 全局引用、迟到回调、共享缓存 | IPC 已提交的操作、孤儿会话 | 宿主授权接口设计遗漏 |
| 长期维护 | 需要每个开发者遵守生命周期纪律 | 两套部署与升级协调 | 所有新增远端能力经过同一条授权路径 |

我选择 C。B 解决故障范围，C 进一步解决权限和工作的关系。

### 3. 推荐的最终结构

```text
App / SSHMonKit / 本机 CLI
          │ 本机控制接口
          ▼
netd · LocalHost（每个本机用户一个）
  ├─ SessionManager / Workspace / Run / Bot / Scheduler
  ├─ Broker / PolicyEngine / EventBus
  ├─ SSH 连接服务、直连池、信任库
  ├─ RemoteAccess（仅此处接受远端操作）
  └─ MembershipSupervisor（持久化与加入、离开状态机）
          │                         │
          ▼                         ▼
  每个 PTY 一个持有进程          MeshRuntime（0 或 1 个）
  master / shell / replay        直装版 meshd，MAS/iOS 进程内
                                 身份、信令、QUIC、共享、远端投递
```

- **LocalHost** 持有所有本机工作的真相。App 继续独占 SSH 秘密材料。网络运行时没有读取 Keychain、访问任意本机控制接口的权限。
- **RemoteAccess** 是宿主为一次入网创建的受限接口。远端只能通过该接口取得会话访问、创建受管工作、提交审批决定。禁止传入 `Local: true` 之类的自报身份。
- **MeshRuntime** 每次入网独立构造。直装版在独立进程运行，崩溃或升级只中断网络。进程拆分需要配合独立[沙箱和权限配置](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingXPCServices.html)才能获得权限隔离。
- **P3-00a 持有进程** 只负责 PTY 生存和回放。授权、控制仲裁、派发、Broker 仍由宿主管理。它与 meshd 解决不同的问题，拆分可以独立实施，所有权契约必须现在一起定义。

### 4. 真正消灭同族缺陷的机制

**每次入网创建一棵访问权限树，远端操作只能通过树上的活节点提交。** 根为 Membership，下面是设备和 Grant，再下面是附着、流、订阅、暂存请求及依赖它的工作。

离开时，宿主在一个提交边界封闭旧根，取消未提交操作，摘除远端附着及租约，关闭依赖工作，随后回收网络资源。新的本机操作完全不经过这棵树。

仅有 `context.cancel()` 无法做到这一点。[Go 官方文档](https://pkg.go.dev/context#CancelFunc)明确说明取消不会等待工作停止。当前 `mesh/ptyhost/attach_input.go:68-99` 在解锁后才写 PTY，`mesh/ptyhost/create.go:81-105` 在登记前已经启动进程，都需要由宿主统一处理提交与关闭的竞争。

验收边界应定义为撤权提交后不再接受旧访问的任何新副作用，已交付操作不自动重放。已执行的命令、已发出的网络字节无法追回。

## 二、对 Claude 草案的新增阻断意见

### P0-1　新账号自动取得所有本机会话，改变了权限模型

草案 `mesh-membership.md:52-54` 允许新账号同账号设备访问全部本机会话，与旧卡 `ACCOUNT-1.md:13` 的不继承原则冲突。

`mesh/ptyhost/caller.go:67-95` 中查看权限同时决定管理权限，`mesh/ptyhost/ctrl.go:93-111` 可以直接终止会话。`mesh/netd/sftp.go:34-39,61-71` 还有以用户主目录为工作目录的文件访问。

**建议默认新入网不继承任何远端开放权限。** 加入时明确授权这张网可以访问哪些本机能力；允许用户授权整台 Mac，但不能由登录动作隐式获得。保留 guest 会话只有原访客可附着的规则。

同一 macOS 用户属于一个信任域，不代表 A、B 两张网络中的远端设备属于一个信任域。

### P0-2　新身份生成和服务端去重仍可能继承旧设备权限

`mesh/netd/state.go:192-196,234-251` 从 machineID 确定性生成节点 ID。移动端也在 `mesh/mobile/mesh_engine.go:263-274` 返回确定性节点 ID。单纯删除身份文件仍可能生成原 ID。

更隐蔽的是 `mesh/server/handlers_nodes.go:133-146,454-486` 按 machineID 去重，并允许继承已批准设备的批准状态。离线登出后切回 A，即使生成新 ID 和密钥，仍可能绕过新设备审批。

另有 `mesh/server/handlers_shares.go:118-121`、`mesh/server/server.go:778-793` 按受赠账号的全部已批准节点重新签发票据。若“共享需重发”也包括收到的共享，现有授权模型同样不满足。

**要求每次 join 使用随机新节点 ID、新密钥、新设备授权。** 硬件标识只用于诊断或配额去重，不能继承安全权限。明确区分发出的共享与收到的账号级共享。

### P0-3　离开时崩溃，旧 Membership 可以复活

草案 `:45-49` 先 close 再删文件。两步之间崩溃，启动仍会按旧记录重建。现有 `mesh/netd/daemon_startup.go:65-87` 分别加载身份与会话。

应有唯一持久化入口，原子提交 `Absent / Joining / Active / Leaving`，仅允许恢复已提交的 Active。离开先封闭准入、持久提交不可恢复状态，再确认成功；崩溃后继续回收。注册成功但本机提交失败的节点也需要服务端回收机制。

不得保留能够重新发布旧身份的刷新回调、独立文件写入者或 Swift 凭据副本。

### P0-4　connsvc 留在宿主时，旧业务可能借新网络继续执行

`mesh/connsvc/tickets.go:47-78,90-117` 的票据源自 Service 生命周期，只有存在 SSH business 时才登记到连接所有者。原生 Mesh PTY 不创建该 business，见 `mesh/connsvc/http_plan_ticket.go:48-71`。

`mesh/netd/connsvc_hooks.go:25-64,102-112` 每次调用动态获取当前 daemon。A 规划完成、切到 B 后才消费票据或重拨，就可能使用 B 的网络。

应在规划时取得不可替换的网络依赖，贯穿票据、拨号、跳板、恢复、转发、SFTP、监控和外部进程。**禁止旧业务重新查询当前 Membership。**

### P0-5　同步副本重新上传可能跨账号泄露

草案 `:63` 建议本机副本加入 B 后与 B 同步。若副本来自 A，可能把 A 的片段、命令和工作区内容上传给 B。

`App/macOS/Snippets/SnippetMeshSyncService.swift:7-9,55-74` 和 `App/iOS/Cockpit/MobileSnippetAccountJournal.swift:38-50,63-78` 已有按账号隔离和显式导入机制，应保留。

本机内容、同步来源、上传授权分别记录。新网络默认不获得旧内容的上传授权，游标、删除记录和待发操作也不得跨域复用。

### P0-6　共享宿主的全量关闭会误杀本机工作

`mesh/netd/daemon.go:548-555` 更新开放策略后调用 `terminateDisallowedBackends`。`mesh/netd/inbound_peer_registry.go:79-82` 在禁止 HostPTY 时直接调用 `ptyManager.CloseAll()`。

`mesh/netd/daemon_startup.go:181,270-273` 和 `mesh/connsvc/service.go:147-154` 证明这是本机与连接服务共享的宿主。`mesh/ptyhost/host.go:288-298` 会终止全部会话。存在未保存工作丢失风险。

必须删除网络层对整个 PTY 宿主的关闭权限，只能撤销自己拥有的访问和子工作。

### P1　草案还缺少三个产品语义

- **离开确认** `:55,83` 的查询和实际结束集合可能不同。由宿主生成有版本的离开计划，提交时若受影响集合变化就重新确认；弹窗区分“结束本机托管”“断开远端附着”“保持运行”。
- **Mesh 历史** `:60-61` 与 `PLAN.md:436` 冲突。建议明确保留允许持久化的本机历史，结束后只读、无恢复权限、绝不自动同步；guest、敏感会话继续遵循禁止持久化规则。这项产品变化需要确认。
- **移动端** `mesh/mobile/mesh_auth.go:263-291` 刷新会调用 `restartDaemon`，`mesh/mobile/mesh_engine.go:166-198` 重建 daemon；`App/iOS/Stores/AuthStore.swift:196-210,279-291` 另有凭据持久化。刷新、休眠和重启必须恢复同一次入网，只有明确 leave 才产生新设备。

## 三、前两轮 P0/P1 逐条复核

以下判定针对原草案，**整类消失**指按其设计完整实现即可成立；**单独修**指草案尚缺必要机制。

| 第一轮 `ACCOUNT-scope-codex.last.md` | 判定 | 理由 |
|---|---|---|
| P0-1 已建立入站访问 | 单独修 | 网络连接归属解决，宿主已取得的操作仍需撤权边界。`mesh/netd/pty_inbound.go:274-318` |
| P0-2 共享授权 | 单独修 | 根关闭解决离网，仍须保留网内单独撤销、到期和后端终止。`mesh/netd/inbound_grants.go:236-269,287-294` |
| P0-3 账号远端会话进入 B | 整类消失 | 创建时明确归属并关闭子会话。历史可见性另按上述 P1 决策 |
| P0-4 已投递审批 | 单独修 | 服务端收件箱、命令、迟到决定和 Broker 接受权均需绑定入网 |
| P1-1 本机标签清空 | 整类消失 | 删除全局封存，目录不依赖登录。`AppModel+TerminalColdRestore.swift:345-375`、`AppModel+SessionDirectory.swift:95-112` |
| P1-2 同步主机残留 | 单独修 | 拆开本机库和网络投影，避免异步删除误伤历史。`AppModel+MeshServerSync.swift:176-206,225-254` |
| P1-3 同服务器切号 403 | 整类消失 | 真正随机的新节点注册解决原 ID 冲突。`mesh/server/handlers_nodes.go:278-285` |

| 第二轮 `account-cards-last.md` | 判定 | 理由 |
|---|---|---|
| ACCOUNT-1 P0 公钥复用 | 整类消失 | 每次加入生成新密钥，重新建立证书及对端身份 |
| P0 未登录 shell 通配 | 单独修 | 删除空 UID 通配仍会由“同账号全部访问”重新引入 |
| P0 刷新与目录迟到 | 整类消失 | 独立 HTTP 客户端和存储所有者解决；Swift 副本须一并迁移。`mesh/netd/daemon.go:2938-2977` |
| P0 可续接后端 | 单独修 | 后端归属解决 detach，启动中的登记仍需原子提交。`mesh/netd/resumable_manager.go:153-177` |
| P0 A→B→A 授权复活 | 单独修 | 新目标 ID 可废旧票据，旧远端租约匹配并未包含宿主入网身份。`mesh/ptyhost/close_verdict.go:66-90` |
| P1 直连 SSH 中断 | 单独修 | Go 池、Swift 凭据绑定、OpenSSH、恢复路径必须同时迁移 |
| P1 远端托管终止 | 单独修 | 离开结束本机附着，远端独立工作由远端宿主决定。`mesh/netd/pty_inbound.go:138-148` |
| ACCOUNT-2 P1 跨层归属 | 单独修 | `mesh/ptyhost/info.go:67-75` 未返回归属，Swift 仍按当前账号组键 |
| P1 目录和存档身份 | 单独修 | `TerminalSessionDirectory.swift:17-23`、`TerminalCheckpoint.swift:319-326` 必须改为稳定宿主身份 |
| P1 登录与账号 ID 混用 | 整类消失 | 本机布局不再删除，网络投影按独立 MembershipID 构造 |
| MAC P1 租约契约矛盾 | 单独修 | `P2-00-interface.md:971,987`，现行 MAC 卡 `:22-23` 已补要求 |
| P1 无输出连续重启 | 单独修 | `TerminalSessionCheckpointController.swift:14-21`、`TerminalSessionEventHandler.swift:227-230` 仍缺租约捕获与保存触发 |
| P1 目录恢复 | 单独修 | `AppModel+SessionManagement.swift:219-220` 仍固定 `.observe`，MAC 卡已纳入 |

## 四、哪些账号作用域可以删除

**P2-09 原有隔离能力必须保留，可以删除的是把 Mesh 账号当成本机连接所有者的假设。**

- `P2-09-pull-contract.md:14-27,31-43` 要求同身份单次认证、实际身份一致恢复、定向供材、原子提交。`P2-09-R12.result.md:241-247` 记录了惰性作废曾导致 P0。直接删除代次会重新打开这些窗口。
- **connsvc / sshcore** 改为本机长期连接池与每次入网独立的 Mesh 连接作用域，共用同一套池实现。直连保留，任意一跳依赖 Mesh 的业务随入网关闭。`mesh/sshcore/pool_retire.go:19-60` 的记录退役顺序、跳板级联及 `pool_scope.go:16-45` 的连接代次继续保留。
- **Provider** 保留实例、epoch、在途请求、完整父链、材料修订、一次性材料来源固定。迁移 `mesh/conn/prompt_events.go:99-138` 与 `AirTTYCredentialBinding+Snapshots.swift:151-191`，删除 `MeshDaemonController.swift:56-61` 的全局切号作废。远端操作不得借本机池或触发本机取材。
- **CheckpointLogin** 删除 Mesh 登录前提，保留存档写入资格、文件版本、删除栅栏、真实 PTY 和 shellGeneration 校验。`TerminalCheckpointLifecycle.swift:24-42,183-197` 的 `staleWrite` 同时防止旧保存覆盖新文件，不能整体删除。
- **容易遗漏的状态** 还有 SSH 主机信任别名、同步记录 UUID、事件回放。`mesh/conn/trust_name.go:43-69`、`AppModel+MeshServerSync.swift:14-29` 仅依赖节点 ID，`mesh/connsvc/events.go:128-139,192-215` 按 daemon epoch 回放。网络来源必须具备完整命名空间，旧投影不得被新入网消费。

## 五、P3 与 P4 是否自然

- **P3-00a** 持有进程记录稳定的执行身份与归属。宿主重启先核对持久化归属，再接管；已经离网的子会话不得复活。另须处理 `agent_local_pty_control.go:99-115` 注入的临时 Hook 地址和令牌，否则 PTY 活着、审批已失效。
- **P3-03/04** 本机及零安装远端由 Mac Broker 裁决，有 netd 的远端由实际 Broker 裁决。修正 `PLAN.md:311,324,328` 的目标冲突。远程投递绑定 Membership、Broker、Attempt、Approval，宿主撤销后旧决定无法提交，本机待审批继续。
- `mesh/server/handlers_nodes.go:82-97` 删除节点仅清理共享和命令，`handlers_inbox.go:589-609` 仍按用户查询审批，`apns.go:1012-1022` 按用户选择推送设备。P3-04 必须补全投递撤销与过期。离线时保证旧决定不能生效，不能承诺立即抹掉已送达手机的内容。
- **P3-05/Bots** 号池使用稳定执行节点身份，不能使用入网节点 ID。服务器 Bot 与 Run 独立存活；编排派发绑定具体 TaskAttempt，失联后结果不明不得自动重发。

命名建议用独立强类型 `LocalHostID`、`MeshPrincipal(serverIdentity,userID)`、`MembershipID`、`MeshNodeID`、`AIProfileID`、`AIProfilePoolID`。SSH 用户名继续叫 `SSHUsername`。禁止新增语义不明确的 `AccountID`。

## 六、落地顺序

| 步骤 | 可独立验收的完整交付 |
|---|---|
| 0 契约 | 先修改 PLAN、P2-00、P2-09，定义权限树、身份、离开事务、历史规则及升级协商。完成 MAC 租约卡 |
| 1 宿主 | 提取 LocalHost 和唯一 RemoteAccess，迁移所有入站操作、授权撤销、PTY 与 Broker，删除网络层全量关闭权限 |
| 2 入网 | 引入唯一 MeshRuntime，同步迁移 netd、mobile、服务端身份注册与撤销，删除全局 session、确定性节点身份和逐项 logout |
| 3 连接 | Go 与 Swift 一起迁移连接作用域、票据、凭据、跳板及恢复，删除旧账号代次；替换 `mesh/netd/conn_account_test.go:147-156` 强制直连中断的旧断言 |
| 4 工作台 | 一次迁移目录、存档、布局、同步投影和离开确认，删除账号级本机封存。完成阶段 2 双轨验收 |
| 5 进程 | 直装版把已验证的 MeshRuntime 移入受限 meshd，删除直装版进程内网络装配；MAS/iOS 继续使用同一实现。P3-00a 独立拆 PTY 持有进程 |

迁移的主要成本是跨语言契约、存档身份迁移、服务端设备注册规则、IPC 版本兼容与故障恢复。步骤 1–4 应在阶段 2 验收前完成，进程拆分不得成为修复撤权的前置条件。

**最终验收**除草案已有场景，再加入撤权时暂停 PTY 创建、输入提交、票据消费、凭据拉取、审批决定和落盘；逐个恢复后验证旧操作无效。覆盖离线离开后强杀重启、A→B→A、跨服务器同 UID、设备审批、关闭远程 PTY 权限、本机直连多通道仍只认证一次，以及 direct/mas 全量 PASS。

**最终判断：值得长期保留的架构核心是本机宿主独占工作、入网独占网络、宿主统一裁定远程访问。** 这样以后增加手机审批、跨机编排和长期 Bot 时，只需要声明工作归属和访问依赖，无须再修改登出流程。