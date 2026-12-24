# 设计 · 本机宿主与 Mesh 入网（第二版）

状态：2026-12-24。Claude 草案经 Codex 对抗审查（`dispatch/MEMBERSHIP-design-codex.last.md`）后改写，待用户确认。取代 ACCOUNT-seal-approvals（作废）与 ACCOUNT-1 / ACCOUNT-2 旧稿。
标准（用户 2026-12-24）：要最好的设计与架构，不是最简单、改动最小的；不为完成功能而完成功能。

## 1. 为什么会有这一族问题

故障矩阵第 7 行（切换账号）连续引出：审批封存被拉回、登出后旧手机的入站流仍可读写、旧票据可用、令牌迟到刷新覆盖新账号、同服务器换号 403、本机标签被清空；顺带发现**关闭「允许远程打开终端」会杀掉全部本机终端**（`netd/daemon.go:555` → `inbound_peer_registry.go:80` → `ptyhost/host.go:288-298`）。

根因：
1. **把 Mesh 账号当成本机工作的主人。** AirTTY 是本机优先的工作台：主机（`servers.v1`，本机 UserDefaults）、密钥、终端、布局、存档、历史、本机代理都在 Mac 上。存档按登录分区、布局按账号存、目录键含账号、切号时封存，都是云服务模型。
2. **网络没有边界。** netd 的 `Daemon` 把网络状态与本机工作混在一起：账号是随时可改的字段，各处按需读取（`connsvc_hooks.go:25-64` 每次动态取当前 daemon）；网络层能直接处置本机工作（`CloseAll`）；远端调用方经由与本机同一套 `Caller` 进入 ptyhost，靠 `Local` 等自报字段区分。
3. **身份不是真正的身份。** 节点 ID 由 machineID 确定性派生（`netd/state.go:192-196`，移动端 `mobile/mesh_engine.go:263-274`），服务器按 machineID 去重并继承已批准状态（`server/handlers_nodes.go:133-146,454-486`）。「换一个身份」做不到。

## 2. 核心不变量

> **本机宿主独占工作；入网独占网络；远端的一切操作只能经由宿主为这次入网颁发的、可撤销的访问接口。**
> **撤销访问不销毁独立存在的工作；依赖这次访问才存在的工作随之结束。**

## 3. 四个维度分开建模

| 维度 | 回答 | 例 |
| --- | --- | --- |
| 工作所有权 | 谁负责保存与继续这项工作 | 本机 shell、本机代理、直连 SSH → 本机宿主；服务器上的 Bot → 服务器宿主 |
| 执行位置 | 进程在哪里运行 | 本机 PTY、远端 PTY、服务器 |
| 网络依赖 | 继续执行是否需要某次入网 | 直连 SSH：否；任何一跳经 Mesh：是（随该入网结束） |
| 访问授权 | 哪个设备现在可以看、操作、审批 | 由入网 + 设备 + 共享授权决定，可撤销 |

例：iPhone 附着 Mac 上已有的 Claude 会话——手机拥有**访问**，Mac 拥有**工作**。Mac 离网，手机失去访问，会话照常运行。

## 4. 架构

```
App / SSHMonKit / 本机 CLI
          │ 本机控制面（只给本机调用方）
          ▼
netd · LocalHost（每个 macOS 用户一个，长期运行）
  ├─ 工作：SessionManager（PTY 会话）/ Workspace / Run / Bot / Scheduler
  ├─ Broker / PolicyEngine / EventBus（本机代理审批）
  ├─ 连接服务：本机连接池（直连 SSH、OpenSSH 回退）、信任库
  ├─ RemoteAccess（每次入网一个，远端操作的唯一入口，可撤销）
  └─ MembershipSupervisor（唯一持久化入口：Absent / Joining / Active / Leaving）
          │                              │
          ▼                              ▼
  （P3-00a）每个 PTY 一个持有进程     MeshRuntime（0 或 1 个，每次入网独立构造）
  master / shell / 回放                身份、令牌与刷新、信令、QUIC/中继/打洞、
                                       共享与票据、远端投递
                                       直装版最终移入受限 meshd 进程；MAS / iOS 进程内
```

- **LocalHost** 是本机工作的唯一真相。App 继续独占 SSH 秘密材料（P2-09 拉取模型不变）。
- **MeshRuntime** 只管网络，不持有、不处置本机工作；拿不到 Keychain，也拿不到本机控制面。
- **RemoteAccess** 由宿主为一次入网创建：远端经它取得会话访问、创建受管工作、提交审批决定。它携带由 MeshRuntime 验证过的设备身份，但**授权由宿主裁定**；不存在 `Local: true` 这类自报身份进入远端路径。
- **访问权限树**：根 = 本次入网（MembershipID），下面是设备与 Grant，再下面是附着、流、订阅、在途请求、依赖它的工作。撤销 = 宿主在**一个提交边界**封闭这棵树：先停止接受新副作用（PTY 输入、创建、票据消费、凭据拉取、审批决定、落盘），再摘除远端附着与租约、关闭依赖工作，最后回收网络资源。`context.cancel()` 不等于停止（取消不等待），提交与关闭的竞争由宿主统一处理（如 `ptyhost/attach_input.go:68-99` 解锁后写 PTY、`ptyhost/create.go:81-105` 登记前已启动进程）。
- **语义边界**：撤销提交后不再接受旧访问的任何新副作用；已交付的操作不重放；已执行的命令、已发出的字节无法追回。

## 5. 身份

- 强类型，禁止再新增含义不明的 `AccountID`：`LocalHostID`（本机宿主稳定身份，与入网无关）、`MeshPrincipal(serverIdentity, userID)`、`MembershipID`（一次入网）、`MeshNodeID`、`AIProfileID` / `AIProfilePoolID`（P3-05 的 AI 号，与 Mesh 无关）、`SSHUsername`。
- **每次 join 生成随机的新节点 ID、新密钥，走新设备授权。** 硬件标识只用于诊断或配额去重，不能继承任何安全权限（改服务器 `handlers_nodes.go` 去重规则）。
- 切回旧账号 = 新设备（用户 2026-12-24 已定）。
- 刷新、休眠、netd 重启、移动端重建 daemon（`mobile/mesh_auth.go:263-291`）都恢复**同一次**入网；只有明确的 leave 才结束它。

## 6. 入网状态机（MembershipSupervisor 独占持久化）

`Absent → Joining → Active → Leaving → Absent`，原子提交；启动时只恢复已提交的 `Active`，`Leaving` 继续回收直到 `Absent`。
- join：生成身份 → 注册节点 → **注册成功后**才提交 `Active` 并发布；失败回到 `Absent`，服务器侧有未完成注册的回收机制。
- leave：宿主封闭本次入网的访问树（第 4 节）→ 提交 `Leaving` → 停止并回收 MeshRuntime → 尽力通知服务器删除节点（连带作废共享、待下发命令、收件箱投递）→ 提交 `Absent`。服务器不可达不阻止本机生效。
- 不允许任何其他写入者（刷新回调、独立文件写入、Swift 凭据副本）重新发布旧身份。
- **离开计划**：宿主生成带版本的离开计划，分三类：「结束本机托管的、依赖本次入网的工作」「断开远端附着（工作保持运行）」「不受影响」。用户确认时如集合已变化则重新确认。

## 7. 远端访问本机工作

- 新入网**默认不开放**本机工作给远端；由用户为这次入网显式授权（即现有「允许远程打开终端」等策略，归属改为本次入网，不再是节点身份上的属性）。
- 关闭该授权 = 撤销 RemoteAccess 上的对应能力（断开远端附着、关闭依赖工作），**绝不**关闭本机工作。删除网络层对 PTY 宿主的 `CloseAll` 权限。
- guest 会话仍只有原访客可附着。

## 8. 连接服务

- 保留 P2-09 拉取模型的全部隔离：同身份单次认证、实际身份一致恢复、定向供材、原子提交（`P2-09-pull-contract.md:14-43`）；保留 `sshcore` 记录退役、跳板级联、连接代次（`pool_retire.go:19-60`、`pool_scope.go:16-45`）。
- 删除的只是「Mesh 账号是本机连接的主人」这个假设：连接作用域分为**本机连接池**（直连，长期）与**每次入网独立的 Mesh 作用域**（任意一跳经 Mesh），共用同一套池实现。直连在换网前后不断。
- 业务在**规划时**取得不可替换的网络依赖，贯穿票据、拨号、跳板、恢复、转发、SFTP、监控与外部进程；禁止旧业务重新查询「当前入网」（`connsvc/tickets.go:47-78,90-117`、`netd/connsvc_hooks.go:25-64`）。
- Provider 保留实例、epoch、在途请求、父链、材料修订、一次性材料来源固定；删除 `MeshDaemonController.swift:56-61` 的全局切号作废。远端操作不得借本机池或触发本机取材。

## 9. App 与 SSHMonKit

- 本机数据（存档、布局、目录、标签）以 `LocalHostID` 为键，不含 Mesh 身份；未入网时同样保存与恢复。删除账号级本机封存（`AppModel+TerminalColdRestore.swift:345-394` 中的封存与按账号布局）。
- `CheckpointLogin`：删除「Mesh 登录」前提，保留写入资格、文件版本、删除栅栏、真实 PTY 与 `shellGeneration` 校验；`staleWrite` 继续防旧保存覆盖新文件（`TerminalCheckpointLifecycle.swift:24-42,183-197`）。
- **网络投影**（对端主机条目、对端列表、iOS 收件箱）按 `MembershipID` 构造；入网变化时整体替换，不异步删本机库。
- **同步内容**（片段、工作区）：本机内容、同步来源、上传授权分别记录；新入网默认不获得旧内容的上传授权，游标、删除记录、待发操作不跨入网复用（保留 `SnippetMeshSyncService.swift`、`MobileSnippetAccountJournal.swift` 的按账号隔离与显式导入）。
- **已结束的 Mesh 会话历史**：允许持久化的保留为本机只读历史，不可恢复、绝不自动同步；guest 与敏感会话仍不持久化。（PLAN 故障矩阵第 7 行随之改写。）
- 切号确认弹窗用第 6 节的离开计划。
- 还要纳入命名空间的：SSH 主机信任别名（`conn/trust_name.go:43-69`）、同步记录 UUID（`AppModel+MeshServerSync.swift:14-29`）、事件回放（`connsvc/events.go:128-139,192-215`）。

## 10. 与后续能力
- **P3-00a**：持有进程记录稳定执行身份与归属；宿主重启先核对持久化归属再接管，已离网的依赖工作不复活；处理 `agent_local_pty_control.go:99-115` 注入的临时 Hook 地址与令牌。
- **P3-03 / P3-04**：本机及零安装远端由 Mac Broker 裁决，有 netd 的远端由实际 Broker 裁决（修正 `PLAN.md:311,324,328`）。远程投递绑定 Membership + Broker + Attempt + Approval；撤销后旧决定无法提交，本机待审批继续。服务器补全投递撤销与过期（`handlers_nodes.go:82-97`、`handlers_inbox.go:589-609`、`apns.go:1012-1022`）。
- **P3-05 / Bots**：号池用稳定执行节点身份，不用入网节点 ID；服务器 Bot 与 Run 独立存活；编排派发绑定具体 TaskAttempt，失联后不自动重发。

## 11. 落地（每步完整交付，不留新旧并存）

| 步 | 交付 | 时间 |
| --- | --- | --- |
| 0 契约 | Claude：PLAN、P2-00、P2-09 契约改动——访问树、身份类型、入网状态机、离开计划、历史规则。并行：MAC-restore-control（进行中） | 立即 |
| 1 宿主 | 提取 LocalHost 与唯一 RemoteAccess；迁移全部入站操作、授权撤销、PTY 与 Broker；删除网络层 `CloseAll` 权限 | 阶段 2 验收前 |
| 2 入网 | 唯一 MeshRuntime + MembershipSupervisor；netd、mobile、服务端身份注册与撤销一起迁移；删除全局 `session`、确定性节点身份、逐项 logout | 阶段 2 验收前 |
| 3 连接 | Go 与 Swift 一起迁移连接作用域、票据、凭据、跳板、恢复；删除旧账号代次；替换 `netd/conn_account_test.go:147-156` 中「切号断直连」的旧断言 | 阶段 2 验收前 |
| 4 工作台 | 目录、存档、布局、网络投影、同步授权、离开确认一次迁移；删除账号级本机封存；双轨验收 | 阶段 2 验收前 |
| 5 进程 | 直装版把已验证的 MeshRuntime 移入受限 meshd；MAS / iOS 继续进程内。P3-00a 独立推进 | 阶段 3 |

每步由 Claude 拆成互不改同一文件的子卡，Codex 审卡后派发。

## 12. 验收（确定性）
- 旧设备已附着：直连、中继的控制流、只读流、共享票据流；离开后全部有界时间内结束，之后读、写、列出、管理、续接全部被拒。
- 提交边界：撤销时分别卡住 PTY 创建、输入提交、票据消费、凭据拉取、审批决定、落盘，逐个放行后旧操作全部无效。
- 离线离开后强杀重启：旧入网不复活。A→B→A：新节点、新设备授权；A 的旧票据与旧租约被拒。跨服务器同 UID 不串权。
- 关闭「允许远程打开终端」：远端附着断开，本机终端全部存活。
- 本机连续：本机 shell、直连 SSH（多通道仍只认证一次）、broker 待审批在换网前后不中断；本机冷恢复带租约仍为 controller。
- App：本机标签、分屏、焦点、可写状态不变；网络投影整体替换；旧账号同步内容不上传到新账号；未入网时重启 App 本机标签照常恢复。
- direct / mas 全量门禁 PASS。
