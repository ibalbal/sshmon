# ACC v3 账号与远程访问专项 · 对抗审查

## 一、总体结论

**`REVISE_BEFORE_SPLIT`**

保留 v3 的本机优先、设备身份持久化、RemoteAccess 统一入口和里程碑 6 拆进程的方向。**当前缺少的是独立于设备身份的上线生命周期、可撤销的资源级授权模型，以及服务端与宿主之间明确的撤权一致性契约。** 这三项必须在 M0 冻结，否则后续实现仍会陷入逐个入口补检查的循环。

审查基线为 **`5f6962a83684b5291e85c2640d673dd02b9669a1`**，包含 `MAC-restore-control` 和 `TERM-size A/B/C`。审查结束时 HEAD 未变化，已跟踪文件相对 HEAD 无差异。全程只读，未修改文件，未运行构建、测试或其他写入性命令。

以下区分现行代码中已经存在的问题、v3 新功能会引入的问题，以及必须保留的既有保障。文件路径均相对仓库根目录。为便于阅读，Swift 引用中的 `Core/` 代表 `Packages/SSHMonKit/Sources/SSHMonCore/`，`docs/` 代表 `docs/refactor/`。

---

## 二、P0 阻断缺陷

### P0-01　持久设备身份使 A→B→A 重新命中旧授权

这是 v2→v3 最重要的变化。

**证据**

- `mesh/ptyhost/close_verdict.go:39-90,95-116`，控制租约与关闭裁定身份包含用户、节点、公钥、Grant、Share，缺少本次上线身份。
- `mesh/ptyhost/detach.go:12-17`，控制者断开后清除 `controllerID`，保留控制租约。
- `mesh/ptyhost/attach_leg.go:93-110`，恢复时匹配旧租约即可重新取得控制权。
- `mesh/netd/tls_identity.go:21-64`，TLS 身份绑定设备密钥和 NodeID，证书有效期长达十年。
- `mesh/netd/daemon_startup.go:160-176`，TLS session cache、连接表、撤销表、可续接后端都由 daemon 持有。
- `mesh/netd/resumable_manager.go:153-177`，可续接后端只按 SessionID、公钥和流类型匹配。

**反例**

Mac 的 A 账号允许 iPhone 操作一个本机终端。Mac 下线、切 B、再切回 A。按照 v3，Mac 与 iPhone 的节点身份、公钥、用户 ID 均未变化，本机终端也应继续存活。

如果只销毁网络对象，然后让新的 RemoteAccess 接回原 PTY，旧控制租约仍可能匹配。此前的“允许这一次”、关闭裁定、后端续接、审批投递也存在同类问题。

**结构性修复**

M0 明确定义以下相互独立的身份。

| 身份 | 所有者 | 生命周期 |
|---|---|---|
| `LocalHostID` | LocalHost | 本机安装及本机数据生命周期 |
| `MeshPrincipal` | 身份库 | 稳定服务端身份域和不可变 userID |
| `DeviceIdentity` | 身份库 | 该账号在本机的随机 NodeID、密钥与设备代次 |
| `OnlineSessionID` | 上线状态机 | 每次成功上线独立生成，永不复用 |
| `AccessID` | RemoteAccess | 一次明确授权的逻辑访问 |
| `SessionIncarnationID` | PTY 宿主 | 一个真实托管会话实例的生命周期 |

远端访问必须绑定宿主和请求方的**本次上线**，并绑定实际授权来源。客户端自报 `OnlineSessionID` 没有授权效力。

```text
LocalHost
 ├─ 本机工作
 │   ├─ 本机 PTY / 直连 SSH
 │   ├─ 本机 Broker / Agent
 │   └─ 本机存档与布局
 └─ OnlineSession
     ├─ MeshRuntime
     ├─ RemoteAccess
     │   └─ 已验证设备或 Grant
     │       └─ AccessID
     │           ├─ 附着、控制租约、待确认请求
     │           ├─ 依赖授权的工作与可续接后端
     │           └─ 流、订阅及配额占用
     ├─ Mesh 连接作用域
     └─ 远程审批转发
```

下线封闭整个 OnlineSession。重新登录创建新根，根据仍有效的长期授权重新裁定访问。

| A→B→A 后应恢复 | A→B→A 后绝不能复活 |
|---|---|
| DeviceIdentity、设备名、批准状态 | 旧 QUIC、TLS 恢复缓存、旧信令及中继授权 |
| 未撤销且未到期的 Share、Grant | 旧签名访问票据、旧 AccessID |
| 仍满足绑定条件的持久设备许可 | 旧“允许一次”和待确认请求 |
| 本机终端、本机 SSH、本机审批 | 旧远端控制租约、关闭裁定、附着 |
| 本机有效存档及本机控制租约 | 旧 Mesh 后端、旧拨号、旧凭据请求 |
| 本机偏好及明确授权的同步来源 | 旧审批投递、旧命令及旧网络事件回放 |

普通 token 刷新和同次上线的链路迁移不换代。登出、换号、移除、强制失效以及不能证明原上线仍有效的崩溃恢复必须换代。

---

### P0-02　单会话共享不能建立在现有 guest 归属模型上

**证据**

- `mesh/ptyhost/caller.go:67-96`，`authorizeManage` 直接等于 `authorizeView`，guest 按会话自身的 GrantID、ShareID、用户匹配，宿主禁止附着访客会话。
- `mesh/ptyhost/create.go:230-245`，共享归属直接写入 Session。
- `mesh/ptyhost/host.go:228-243`，撤销 Grant 或 Share 会终止匹配的 Session。
- `mesh/ptyhost/ctrl.go:26-47,49-91,93-111`，同一控制入口提供列表、检查、创建、改名和结束。
- `mesh/netd/pty_inbound.go:213-246`，同一流既能附着已有会话，也能创建进程。

**反例**

把本机正在运行的 Claude 终端共享给外部用户。若直接给原 Session 填入 GrantID，会改变原会话归属，导致主人无法附着，撤销共享还会杀掉本机工作。

若只放宽 `authorizeView`，则管理权限跟随查看权限扩张，访客可能获得结束或改名能力。

**结构性修复**

把工作归属和访问授权拆开。

| 会话类型 | 工作所有者 | 访客撤权后的行为 |
|---|---|---|
| 本机已有会话 | LocalHost | 摘除访客附着，进程继续 |
| 自己设备远程创建的本机工作 | LocalHost，按产品规则确认 | 撤销远端访问，独立工作继续 |
| 外部 guest 创建的托管 shell | 对应的受限工作所有者 | 立即结束 |
| 本机已有会话的单会话共享 | 原工作所有者 | 原会话归属完全不变 |

单会话授权绑定 `LocalHostID + SessionIncarnationID`，必要时再绑定允许的 shell generation。禁止根据会话名称、标签、可复用的 SessionID 或当前选中标签推断目标。

单会话共享初版建议只允许 `observe` 和经明确授予的 `operate`。禁止创建新 shell、分屏创建新会话、管理其他会话、SFTP、HOST_SSH、端口转发、局域网访问及审批。

原会话结束后，授权进入终态。不得自动指向重建的 shell。

---

### P0-03　“只看”与现有 observer 的权限不同，还存在历史输出泄露

**证据**

- `mesh/ptyhost/arbitration.go:222-275`，已附着者发送 `claim_control` 即可取得控制权。
- `mesh/ptyhost/attach_leg.go:74-82`，`takeover` 直接降级原控制者。
- `mesh/ptyhost/attach_input.go:69-100,119-132`，共享写模式允许非控制者输入及调尺寸。
- `mesh/ptyhost/size.go:185-225`，最新的尺寸提交实现也允许共享写模式下的非控制者提交尺寸。
- `mesh/ptyhost/arbitration.go:293-309`，控制者能改变全会话写模式。
- `mesh/ptyhost/attach_input.go:171-215`，控制者能发送关闭请求并终止进程。
- `mesh/ptyhost/attach_leg.go:113-134`，回放游标依据请求偏移和 ring buffer 基址计算，没有共享开始边界。

**反例**

一位“只看”接收者在共享写模式下附着，即使界面隐藏输入框，协议仍可能允许输入和尺寸修改。另一种情况是访客通过回放偏移读取共享之前的终端历史，其中可能包含私人命令、路径或敏感输出。

**结构性修复**

每个 attachment 持有宿主签发的不可扩张权限集合。控制仲裁只能在具备相应权限的 attachment 之间进行。

| 操作 | 只看 | 可操作 | 宿主 |
|---|---:|---:|---:|
| 接收授权范围内的输出与尺寸事件 | ✓ | ✓ | ✓ |
| 输入、粘贴、终端自动应答 | ✗ | 获得控制权后 | ✓ |
| 调整真实 PTY 尺寸 | ✗ | 获得控制权后 | ✓ |
| 请求控制权 | ✗ | ✓ | ✓ |
| 强制抢占主人 | ✗ | 默认禁止 | ✓ |
| 改写全会话 writeMode | ✗ | ✗ | ✓ |
| 结束、重命名 | ✗ | 默认禁止 | 明确管理权限 |
| 新建、分屏创建 | ✗ | 单会话禁止 | 按权限 |

新增 `visibleFromOffset` 或等价的共享输出起点，由宿主确定并在恢复时保持。共享前历史默认不可读。若需要展示初始屏幕，必须由用户明确同意当前画面可见，并保证快照没有夹带此前 scrollback。

**还必须明确一条真实安全边界。** 对已有交互 shell 授予任意输入，接收方就可能通过 shell 本身访问该 OS 用户有权访问的文件、网络和程序。`mesh/ptyhost/process_unix.go:44-71` 显示进程以宿主环境和工作目录启动。

因此“可操作但禁止 SFTP”只能保证 AirTTY 的 SFTP 接口关闭，不能承诺文件系统隔离。若产品承诺访客无法接触宿主其他资源，需要独立 OS 权限域或受限执行环境。

---

### P0-04　能力表尚未覆盖全部入口，策略签名也没有完整防止远程扩权

**证据**

- `mesh/netd/inbound_stream_auth.go:109-139,149-175`，PTY、PTYCtrl、SFTP 共用 `AllowHostPTY`。
- `mesh/netd/sftp.go:34-44,55-71,119-136`，SFTP 以宿主目录运行，并在普通、可续接路径重复使用 PTY 权限。
- `mesh/conn/planner.go:147-155`，HOST_SSH 的 SFTP 卸载同样依赖 `SupportsPeerPTY`。
- `mesh/netd/conn_runtime.go:120-128`，该能力直接来自 `AllowHostPTY`。
- `mesh/proto/models.go:352-369,392-417`，节点策略签名覆盖现有字段，以正负十分钟为有效时间窗口。
- `mesh/server/handlers_nodes.go:658-699`、`mesh/netd/daemon.go:3560-3572,3600-3611`，双方提权判断均遗漏 metrics。
- `mesh/proto/models.go:420-446`，注册持钥证明只覆盖 NodeID、公钥、签署时间。
- `mesh/server/handlers_nodes.go:353-385`，注册更新还会写入其余策略字段。

这里需要纠正一个概念。`VerifyNodeSelfPolicy` 验证的是**节点自己签署的策略**。服务端签署的是 GrantTicket，两种签名不能互相替代。

**修复**

统一授权结果必须由 RemoteAccess 计算，建议冻结以下交集关系。

```text
有效权限 =
    平台实际支持范围
  ∩ 本机明确许可上限
  ∩ 当前设备批准状态
  ∩ 当前账号、共享或团队授予范围
  ∩ 当前资源与目标限制
  ∩ 已完成的必要确认
```

其中：

- 本机禁止始终具有最高优先级。
- 服务端可以收紧权限，不能替本机设为允许。
- 每次询问不能被目录布尔值、旧签名或其他共享的确认记录满足。
- 注册与策略更新分开。注册持钥证明不能充当策略签名。
- 新策略签名必须覆盖全部能力、端口、网段、资源范围、设备身份域和单调递增的 `policyRevision`。
- 单调修订由策略所有者维护，拒绝旧策略覆盖新策略。当前十分钟时间窗口不足以保证这个性质。
- 本机偏好、服务端展示投影、运行中授权分别承担不同职责。服务端目录不得反向覆盖本机偏好。

`PingDiag`、`PeerHello`、只读 Agent 排查、监控卸载、自动探测也必须进入同一张入口矩阵，禁止以默认分支放行新流类型。

**信息披露**

`mesh/netd/inbound_streams.go:101-108,161-177` 当前将 Hello 当 PTYCtrl 授权，随后返回完整对端能力；`mesh/connsvc/control_protocol.go:19-30` 返回服务实例 ID。

`mesh/ptyhost/info.go:67-91` 和 `mesh/ptyhost/arbitration.go:117-139,157-177` 还会返回标签、ServerID、路由、附着者名称、节点、实例标识等信息。

建议将协议协商与业务授权拆开。Hello 只返回协议兼容性和当前连接所需的最小能力信息，不触发确认，不占业务配额。List、ListInfo、Inspect、presence、open 响应都按授权对象生成受限视图。禁止单会话访客枚举其他目标，未授权和不存在的目标应采用一致的外部错误语义。

---

### P0-05　可续接后端存在跨授权复用，限制网段和端口也可能失效

这是此次审查发现的一个独立于登出的阻断项。

**证据**

- `mesh/netd/resumable_manager.go:153-177`，查找时只核对 SessionID、调用者公钥、流类型。
- `mesh/netd/resumable_manager.go:192-199`，并发登记发生冲突时，已有后端分支甚至只核对公钥。
- `mesh/netd/inbound_streams.go:222-248`，SUBNET_TCP 优先恢复已有后端，随后才进入新目标验证。
- `mesh/netd/local_forwards_inbound.go:55-74`，检查请求端口后，复用后端没有再次绑定后端原始端口。
- `mesh/netd/host_ssh.go:217-238`、`mesh/netd/sftp.go:119-145`，同样按旧后端索引恢复。
- `mesh/netd/inbound_peer_registry.go:66-100`，当前策略缩减处理没有覆盖任意网段缩小。
- `mesh/proto/policy.go:163-200`，禁止回环及链路本地地址，但 LAN 自动授权仍可能包含宿主自己的局域网地址。

**反例**

同一设备持有两个不同作用域的共享。一个允许访问更大的网段或不同端口，另一个限制更严。由于底层恢复键没有绑定授权来源和实际目标，当前授权无法证明自己有权继续使用此前建立的后端。

**修复**

恢复必须查找由同一逻辑访问持有的后端。

```text
BackendKey =
    OnlineSessionID
  + AccessID
  + 已验证对端身份
  + GrantID / 授权来源
  + StreamKind
  + 规范化及已验证的实际目标
  + BackendID
```

- 普通查找与并发登记冲突必须使用同一套匹配语义。
- SUBNET_TCP 保存实际解析并批准的 IP、端口和网段约束。
- LOCAL_PORT 与 HOST_SSH 保存原始有效端口。
- 策略缩小时按真实目标撤销不再满足要求的后端，包括已 detach 的后端。
- 恢复目标缺失或授权不同，返回 `resumeUnavailable`，禁止隐式创建替代后端。
- 局域网能力默认排除宿主自身接口地址，避免与“SSH 到本机”“指定端口转发”的独立能力冲突。

保留 `mesh/netd/inbound_streams.go:301-331` 已有的 DNS 解析后目标检查和双重网段交集，将它收进统一目标授权实现。

---

### P0-06　离线票据无法实现 v3 所承诺的立即撤销

**证据**

- `mesh/server/handlers_shares.go:118-121`、`mesh/server/server.go:778-793,810-850`，票据包含接收方账号全部已批准节点的公钥。
- `mesh/proto/models.go:555-564`，票据默认 12 小时，最长 24 小时。
- `mesh/netd/inbound_stream_auth.go:69-96`，本地验票检查签名、调用者公钥、目标节点，没有验证当前宿主上线代次及实时授权。
- `mesh/netd/inbound_grants.go:83-110,347-375`，目录项缺失仍允许先登记，随后异步刷新。
- `mesh/netd/inbound_grants.go:60-68`，目录缺少活跃流记录时保留已知到期时间。
- `mesh/server/server.go:1097-1108`，撤销快照最多 1024 条。
- `mesh/netd/state.go:33`、`mesh/netd/inbound_grants.go:245-257`，本地撤销集合按 4096 条裁剪。
- `mesh/netd/daemon.go:378-411`，QUIC 接收先于异步目录同步。
- `mesh/netd/daemon.go:1006-1012`，已有服务器公钥时允许跨账号握手进入后续流授权。

**反例**

Mac 与协调服务器断联，仍能使用 LAN。用户从另一设备撤销共享，Mac 尚未收到撤销信息。只要旧签名票据仍有效，现行模型支持离线验票。

即使不考虑网络分区，宿主刚恢复上线、撤销列表被裁剪、旧目录尚未刷新，都可能出现同样问题。

**必须明确的分布式限制**

断联宿主无法知道服务器刚刚发生了什么。允许断联期间继续凭旧票据访问，就无法同时保证服务端撤销立即在宿主生效。

**推荐采用服务端权威授权、宿主实时执行的模型。**

1. 服务端持有 Share、Grant、设备及其有效状态的唯一权威记录。
2. 宿主上线处于 `Connecting` 时，远端入口保持封闭。
3. 完成设备验证、有效授权快照及有序增量订阅后再开放。
4. 新建远端访问需要取得当前有效的授权决定，不能凭长期离线票据独立准入。
5. 信令失联、授权订阅出现缺口或有效租约耗尽时，宿主关闭相关远端访问。重同步完成后重新裁定。
6. 服务端撤销提交后立即停止签发和转发，等待宿主确认关闸，或等待有明确上限的授权租约失效。
7. 尚未得到宿主确认时，界面显示“撤销已提交，等待设备确认”。

需要在 M0 明确区分两个时间点。

- **宿主撤权提交后**，保证旧访问零新增副作用。
- **服务端收到撤销后**，远端生效时间受传播、失联检测及授权租约上限约束。

若用户要求断联时绝对禁止任何新增远程操作，新操作必须在线取得授权。已有长连接仍须明确可接受的失联检测上限。

撤销记录可以用于诊断和提供明确错误，不能再承担授权安全的最终责任。

---

### P0-07　单人撤销之后允许凭原共享码重新领取

**证据**

`mesh/server/handlers_shares.go:340-367,388-410` 先递增领取次数，再查询未撤销 Grant。代码明确允许撤销后重新领取并分配新的 GrantID。

`mesh/server/handlers_shares.go:466-491` 单独撤销只更新对应 Grant，没有在 Share 下禁止该接收方再次领取。

**反例**

共享链接仍有效且还有领取次数。主人点击“撤销某人”，这一接收方仍持有原链接，现有业务语义允许重新取得授权。

**结构性修复**

将 Share 下的接收方关系建模为稳定记录。

```text
ShareRecipient(shareID, granteePrincipal)
    Active → Revoked
           → Reinstated（仅主人明确执行）
```

- 单人撤销同时禁止该账号继续使用原共享码领取。
- 接收方主动退出与主人撤销应是不同操作。
- 整共享撤销为不可逆终态。
- 相同账号重复领取活跃授权返回原结果，不重复消耗领取次数。
- 领取、撤销、延长及设备移除在同一个服务端事务模型中序列化。

如果产品希望撤销后允许重新领，需要将操作命名为“结束当前授权”，并另行提供真正的接收方封禁。推荐采用前者。

---

### P0-08　RemoteAccess 必须控制副作用提交，同时移除网络层对整个宿主的关闭权限

**证据**

| 当前入口 | 已核实的边界问题 |
|---|---|
| PTY 输入 | `mesh/ptyhost/attach_input.go:69-100`，锁内判断后解锁写入 |
| PTY 创建 | `mesh/ptyhost/create.go:57-105`，预留资源后启动进程，随后登记 |
| PTYCtrl | `mesh/netd/pty_inbound.go:294-332`，执行控制操作后再处理取消 |
| PTY 附着 | `mesh/ptyhost/attach.go:81-107,284-305`，假定调用者已获授权并直接修改仲裁状态 |
| SFTP | `mesh/netd/sftp.go:148-168`，先启动服务 goroutine，再登记后端 |
| HOST_SSH | `mesh/netd/host_ssh.go:236-262`，拨号后检查并登记 |
| SUBNET_TCP | `mesh/netd/inbound_streams.go:235-266`，拨号、登记和附着分离 |
| LOCAL_PORT | `mesh/netd/local_forwards_inbound.go:74-107`，拨号后重复检查 |
| TCP 转发 | `mesh/netd/inbound_tcp_bridge.go:9-34`，通过取消回调关闭双向复制 |
| 可续接写入 | `mesh/netd/resumable_session.go:226-247`，检查 context 后写入后端 |

已有的 `shareLaunch.revoked` 和登记失败后的进程回收值得保留其意图，但不能保证尚未登记的进程从未产生副作用。

**`CloseAll` 全部生产调用分类**

| 位置 | 当前行为 | 裁定 |
|---|---|---|
| `mesh/netd/inbound_peer_registry.go:79-82` | 禁止 PTY 时关闭全部 PTY | 必删 |
| `mesh/netd/daemon.go:432` | daemon 关闭时关闭 Mesh 转发 | 移交 MeshRuntime |
| `mesh/netd/daemon.go:455` | daemon 关闭时关闭全部 PTY | 只允许真实 LocalHost 终止 |
| `mesh/netd/daemon.go:458` | daemon 关闭时关闭可续接后端 | 移交对应运行时 |
| `mesh/netd/daemon.go:2748-2756` | Logout 逐项关闭转发及连接 | 删除逐项清理 |
| `mesh/connsvc/service.go:188-204` | 服务退出时关闭自有 SSH 宿主及转发 | 保留真实服务退出语义 |

尤其是 `mesh/netd/daemon.go:548-555` 调用 `terminateDisallowedBackends`，当新策略的 PTY 为 false 时，即便修改的是其他策略，也可能进入全量关闭。

`mesh/netd/daemon_startup.go:181,269-274` 和 `mesh/connsvc/service.go:147-153` 证明该宿主可能同时承载本机 PTY 与 SSH PTY。误杀属于数据丢失风险。

**结构性修复**

采用统一的受限操作所有者，至少提供以下语义。

```text
BeginOperation      在仍开放的访问下取得操作资格
CommitSideEffect    在所有者处完成不可逆操作的准入
RegisterResource    将资源交给仍存活的访问所有者
Seal                原子封闭准入、撤销未提交操作
CloseAndWait        锁外关闭、取消、等待在途操作结束
```

具体实现可以使用串行执行器、短临界区和在途操作计数。不得持全局锁执行阻塞网络 I/O。

撤权完成必须覆盖已经取得引用但尚未提交的操作。对于已经提交到 OS、网络或进程的操作，明确不承诺追回已执行命令或已交付字节。

另有一个容易漏掉的设计问题。`mesh/netd/daemon.go:1329-1336` 的 `closeActiveConns()` 遍历 `activeConns`，入站连接另见 `mesh/netd/daemon_status.go:61-84` 的 `incomingConns`。`mesh/netd/inbound_streams.go:56-73` 又使用 daemon 根 context 接受流。单独关闭一个连接表不能承担下线语义。

**接口必须分型。** 删除通用 `Caller.Local`、空 `hostUserID` 通配和未经授权即可取得原始 `*Session` 的远程路径。只让本机控制面持有本机工作接口，远端持有由宿主构造的受限操作接口。

`mesh/connsvc/stream_pty_hosted.go:54-61`、`mesh/connsvc/http_pty_sessions.go:110-118` 两处 `Caller{Local:true}` 的默认构造也必须一起迁移。

---

### P0-09　远端移除设备、新设备审批和机器继承仍缺少完整安全闭环

**证据**

- `mesh/netd/state.go:192-196,234-251`，使用确定性 NodeID。
- `mesh/netd/machine_id.go:64-82`，读取配置、设备文件或硬件标识。
- `mesh/mobile/mesh_engine.go:263-274`，返回确定性节点 ID。
- `App/iOS/MobileBridgeClient.swift:16-45,52-58`，运行时启动前写入设备标识文件。
- `mesh/server/handlers_nodes.go:123-150,152-185`，不仅按 machineID 去重，还能按离线、系统类型和主机名删除历史节点。
- `mesh/server/handlers_nodes.go:287-305`，允许匹配 machineID 的新密钥覆盖旧节点。
- `mesh/server/handlers_nodes.go:454-486`，存在替换审批继承和配额例外。
- `mesh/server/handlers_nodes.go:82-119,801-835`，删除节点及关联记录，断开信令、中继并通知 Grant 撤销。
- `mesh/server/handlers_nodes.go:427-445`，不存在的指定 NodeID 可以进入新注册流程。

**新增问题一：审批操作本身缺少已批准设备约束。**

`mesh/server/server.go:497,507-512` 将安全设置、设备审批等操作挂在普通账号认证之下。`mesh/server/handlers_nodes.go:574-601` 检查账号归属或管理员权限，`mesh/server/handlers_auth.go:534-553` 可改变 `RequireNodeApproval`。

因此，仅删除 machineID 继承，仍不足以让“新设备需要我批准”成为真实的安全边界。

**新增问题二：已有信令身份没有绑定本次上线。**

`mesh/server/signal.go:357-380` 和 `mesh/server/relay.go:541-579` 主要核对账号与 nodeID 归属。新的设备批准协议必须保证信令、WSS Relay、HTTP 敏感操作使用经认证的设备登录身份。

**修复**

1. 设备注册、恢复已有设备、移除设备分成独立操作。
2. 注册要求通过设备持钥验证，只允许随机身份。
3. `Removed` 为不可回退终态。服务端保留最小永久退役记录，禁止旧 NodeID 或已退役密钥重新成为有效设备。
4. 待批准登录只能访问必要的认证、审批状态和退出接口。不能批准自身、关闭审批要求、管理其他节点、获取共享数据或订阅正常目录。
5. 已批准设备的移除、改变安全设置、批准其他设备要求可信现有设备或明确的强认证恢复流程。
6. 删除 `deduplicateOwnerNodesTx`、`deduplicateOwnerNodes`、`replacedApprovedMachine`、machineID 换钥例外及主机名删除逻辑。

**被移除设备的本地处理**

| 收到的结果 | 本地动作 |
|---|---|
| token 过期、401、刷新失败 | 关闭上线，保留身份 |
| 临时失联、服务器不可用 | 关闭远端准入，保留身份 |
| 待批准、批准被暂停 | 关闭访问，保留身份 |
| 经验证的 `deviceRemoved` | 提交不可恢复移除状态，销毁该身份及关联授权 |
| 服务器身份变化 | 隔离旧记录，等待明确处理 |

离线设备无法立即物理擦除自身密钥。服务端必须先保证该身份逻辑永久失效，本机下次取得可信移除结果时完成清除。

---

### P0-10　Logout All 不能只撤销 refresh token，还必须处理独立授权通道

**现有可复用实现**

- `mesh/server/handlers_auth.go:264-275`，普通登出只更新一条 refresh token。
- `mesh/server/crypto.go:28,77-102`，access token 有效期两小时，已有 TokenVersion。
- `mesh/server/server.go:671-686`，认证时已经验证 TokenVersion。
- `mesh/server/handlers_auth.go:360-384`，修改密码时已经实现版本推进、refresh token 全量撤销、信令和中继断连。
- `mesh/server/relay.go:455-471`，已有用户级中继断开。

**不能遗漏的通道**

- `mesh/server/udp_relay.go:492-513,836-848`，UDP Relay token 根据 NodeID 和到期时间验证，断开映射本身没有消耗旧 token。
- `mesh/server/snapshots.go:538-567`，Watch token 具有独立认证路径。
- `mesh/server/apns.go:1012-1022`，推送设备按用户选择。
- `mesh/server/handlers_auth.go:294-326`，旧 refresh token 作废与新凭据签发分别进行。Logout All 必须和刷新签发共享序列化边界。

**修复**

复用已有 TokenVersion 基础设施，建立统一认证会话所有者。

- 单设备登出撤销本次登录及其凭据族。
- 全部登出在事务中推进账号 TokenVersion、关闭全部登录会话、撤销 refresh token 与相关 Watch 授权。
- 事务提交后断开信令、WSS Relay、UDP Relay，终止 APNs 后续投递资格。
- UDP Relay 的授权校验必须感知有效设备和会话代次。
- 所有客户端转入 Offline，保留 DeviceIdentity 和长期共享关系。
- refresh 请求不能在全量登出后签发新的有效凭据。
- 已建立的设备间 QUIC 使用 P0-06 的一致性规则收口。

---

### P0-11　身份库与在线状态机仍需解决跨崩溃的单一写入者问题

**证据**

- `mesh/netd/state.go:47-62`，身份文件和会话文件独立。
- `mesh/netd/daemon_startup.go:63-89`，分别加载后立即建立 TLS 与连接服务。
- `mesh/netd/daemon.go:2704-2729`，先设置 LoggedIn，保存后才注册和同步。
- `mesh/netd/daemon.go:2794-2808,2938-2976`，刷新可以在异步完成时更新 daemon 当前会话。
- `mesh/netd/state_tx.go:99-122`，刷新原地修改当前 session，还可更新服务器公钥及用户。
- `mesh/mobile/mesh_auth.go:149-172,230-263,266-291`，Go 写 `session.json`，恢复和刷新会重建 daemon。
- `mesh/mobile/mesh_engine.go:168-198`，已有 `expected` 比较，但仍执行关闭、写文件、重建、同步。
- `App/iOS/Stores/AuthStore.swift:148-165,196-210,279-295`，Swift 另存 Keychain Bundle。
- `App/iOS/Stores/AuthStore.swift:312-323`，部分异步状态回写仅比较 user.id，A→B→A 不能区分。

**修复**

由 MembershipSupervisor 独占身份选择、凭据修订、上线状态和恢复事务。iOS Keychain 可以作为其安全存储后端，Swift `AuthStore` 只持有脱敏投影与界面状态。

建议 M0 冻结如下状态机。

```text
Offline
  → Connecting(operationID, identityRef)
  → Online(onlineSessionID, credentialRevision)
  → GoingOffline(operationID)
  → Offline

DeviceIdentity
  Provisioning → Registered → Removed
```

身份记录与上线记录分别建模，持久化拥有一个原子可见的提交入口。

| 崩溃点 | 恢复规则 |
|---|---|
| 生成身份后、注册前 | 复用同一待注册身份，按 operationID 重试 |
| 注册成功、本机未提交 | 幂等查询并完成注册，不生成第二个节点 |
| 换号中途 | 先完成原账号不可恢复的下线，再决定是否继续目标登录 |
| 服务端已移除、本机未删 | 获取退役结果，完成本地清除 |
| 本机进入移除、服务器未确认 | 本机保持不可上线，继续提交移除操作 |
| refresh 成功、响应或落盘丢失 | 支持幂等轮换恢复，无法证明时重新认证并保留设备身份 |
| 旧刷新迟到 | 只能提交到原上线所有者，所有者已关闭则丢弃 |

关键要求是先阻止旧根继续接受远端操作，持久提交 `GoingOffline`，随后完成回收。启动时不能从 `Connecting`、`GoingOffline` 或部分写入的凭据恢复远端准入。

---

### P0-12　未登录仍可能发送探测、建立端口映射，且 UPnP 存在永久映射路径

这是隐私审计 P0-1 需要扩大的部分。

**完整创建与唤醒路径**

| 路径 | 证据 |
|---|---|
| daemon 创建时构造 MagicSock、PortMapper、接口候选、QUIC listener | `mesh/netd/daemon_startup.go:209-240` |
| 启动 LAN discovery、QUIC、Relay recovery、NAT keepalive | `mesh/netd/daemon.go:378-386` |
| 未登录但配置了 STUN 地址时主动探测 | `mesh/netd/daemon.go:399-411` |
| 网络切换刷新接口、映射和 NAT | `mesh/netd/daemon.go:2387-2411` |
| 启动后 150ms 探测及周期续租 | `mesh/netd/daemon.go:2556-2578,2601-2622` |
| 更新网络偏好主动触发探测 | `mesh/netd/conn_runtime.go:162-191` |
| 休眠恢复先启用 LAN 与 PortMapper | `mesh/netd/hibernation.go:69-95` |
| STUN 及候选收集 | `mesh/netd/magicsock.go:1500-1535,1598-1628` |
| LAN 信标发送设备身份及端口 | `mesh/netd/lan_discovery.go:185-195,267-306` |
| Go 默认开启 | `mesh/netd/state.go:316-320` |
| Swift 默认及缺字段解码开启 | `Core/Mesh/MeshDaemonModels.swift:9-12,23-28` |

**新发现：只调用 `PortMapper.Close()` 仍不充分。**

- `mesh/netd/portmapper.go:80-110`，启动探测时检查 enabled，完成后独立存放结果。
- `mesh/netd/portmapper_status.go:65-82`，Close 清空当前映射，并尝试删除，没有封闭迟到的 `storeMapping`。
- `mesh/netd/portmapper.go:634-648`，有限租约失败后尝试租期为 0 的永久 UPnP 映射。
- `mesh/netd/portmapper.go:725-759`，删除请求没有完整确认，NAT-PMP 和 PCP 发送后即关闭。

**修复**

P0-1 必须作为完整 MeshRuntime 生命周期迁移。

- Offline 期间根本不创建 Mesh UDP socket、QUIC listener、LAN discovery、映射器或 STUN worker。
- 默认 `EnablePortMap=false`，公共 STUN 同样默认关闭并显式授权。
- Go 和 Swift 的初始化、缺字段解码、旧偏好迁移同步修改。
- 单一映射所有者管理创建、续租、网络变化、删除及在途请求。
- 关闭时先禁止新映射和续租，取消并等待正在进行的探测，随后删除已有或迟到成功的映射。
- 删除自动回退永久 UPnP 映射的行为。只支持永久映射的路由器默认不启用自动映射。
- 采用有限租约、可观察的删除结果和失败状态。断电、路由器失联时不能承诺立即清除路由器记录。

还有一个直接影响拆卡的隐藏依赖。`mesh/netd/daemon_startup.go:242-246` 在 `startMeshTransport()` 内初始化 Agent Broker，`mesh/netd/agent_broker_control.go:394-425` 又从 Mesh identity 获取默认节点 ID。

**提取 MeshRuntime 之前必须先将 Broker、Hook listener 和 ResumeScheduler 移到 LocalHost。** 否则解决离线探测时会破坏离线 AI 审批。

---

### P0-13　远端 PTY 环境白名单必须覆盖两种创建入口

**证据**

- `mesh/netd/pty_inbound.go:227-240`，普通 PEER_PTY 传入 `Command`、`Args`、`Cwd`、`Env`。
- `mesh/ptyhost/ctrl.go:49-78`，PTYCtrlCreateSession 也能传入相同字段，并且能创建无初始流的后台会话。
- `mesh/ptyhost/launch.go:79-107`，两条路径最终共用 LaunchSpec 校验。
- `mesh/ptyhost/env.go:14-77,257-286`，使用黑名单。
- `mesh/ptyhost/env.go:114-116`，UTF-8 检查为子串匹配。
- `mesh/ptyhost/process_unix.go:53-57,236-237`，派生进程继承 `os.Environ()`。
- `mesh/netd/cmd/sshmon-netd/main.go:23-24`，启动设置 QUIC 环境变量。
- `mesh/netd/agent_local_pty_control.go:92-131`，本机 Agent 有合法 Hook 环境注入需求。

**修复**

在 RemoteAccess 边界定义类型化 `RemoteTerminalOptions`，所有远端创建路径只能由该类型构造启动参数。

- 允许限定值的 `COLORTERM`。
- 允许经过完整语法和 UTF-8 校验的 `LANG` 及明确列举的 `LC_*`。
- `TERM` 作为独立字段验证。
- 禁止远端覆盖代理、`SSH_AUTH_SOCK`、`AIRTTY_HOOK_*`、PATH、加载器及其他任意变量。
- `ProcessEnv`、进程句柄、启动回调只属于本机内部接口。
- 从派生 PTY 基础环境剥离 `QUIC_GO_DISABLE_RECEIVE_BUFFER_WARNING`，Unix 与 Windows 同步覆盖。
- 本机 Hook 由可信本机启动路径生成和覆盖。
- 只看、附着已有会话的请求禁止携带任何启动参数，避免无意开放工作目录探测或命令执行。

保留 B 侧原有本机代理环境的产品语义，同时禁止 A 通过协议替换 B 的环境变量。这个边界也不能被宣传为任意 shell 执行后的 OS 级环境隔离。

建议并入 M1，原独立 P0-3 卡撤销，避免两张卡同时重构 LaunchSpec。

---

### P0-14　Relay-Only 目前只能控制部分数据面，无法满足隐私承诺

**直接冲突**

- `docs/design/mesh-membership.md:90-94`，默认查看状态允许。
- `docs/design/isolation-privacy-audit-20261225.md:91`，取消静默默认 `AllowHostMetrics: true`。
- `mesh/netd/state.go:238-248`、`Core/Mesh/MeshNodeModels.swift:92-102`，当前默认仍为 true。

**建议采用隐私审计的默认值，查看状态初始设为禁止，首次明确开启后持久保存。** 这一项需要用户拍板。

#### 监控存在独立于 RemoteAccess 的云端读取路径

`mesh/netd/daemon.go:3234-3249` 启动信令后立即上报 metrics。

`mesh/server/signal.go:487-498` 将数据写入 SnapshotPool，还会交给告警模块。

`mesh/server/snapshots.go:664-725` 按账号和共享投影读取快照。`mesh/server/server.go:1068-1077` 将共享的 metrics 字段直接写入接收方视图。

因此仅在 `StreamPeerMetrics` 上增加询问，不能覆盖服务器快照、Watch 和告警路径。

另有 `App/macOS/Mesh/MeshDaemonController+SnapshotSync.swift:193-209` 的主动报告路径，应检查每条报告的来源和上传授权。

建议把以下三项分开建模：

1. 直接查看当前设备实时监控。
2. 允许上传监控快照及产生云端告警。
3. 允许其他设备或共享接收方读取已有快照。

“允许这一次”不应自动打开持续上报。如果云端快照暂时无法执行按次授权，该模式下只允许实时直连监控。

#### Relay-Only 泄露面

| 信道 | 当前证据 | 必要措施 |
|---|---|---|
| 注册 | `mesh/netd/daemon.go:2841-2854,2871-2888` | 注册前确定隐私模式，禁止提交网络候选和自动主机指纹 |
| HTTP 目录 | `mesh/server/handlers_nodes.go:17-19`、`mesh/server/server.go:1001-1012,1068-1080` | 统一按查看方生成最小视图 |
| 节点信息 | `mesh/server/models.go:184-211` | 处理 Hostname、OSType、Version、Name、NAT、HomeRelayID、HostSSHUser 等字段 |
| 同账号和跨账号更新 | `mesh/server/server.go:1209-1229,1263-1289` | 禁止复制完整 ownerView 后零散覆盖 |
| 双向打洞 | `mesh/server/signal.go:530-535,559-587` | 任一方要求隐私中继时禁止打洞 |
| 客户端打洞 | `mesh/netd/daemon.go:1480-1489,2112-2134,3389-3413` | 禁止主动打洞、被动学习地址、直连升级和预热 |
| 数据面 | `mesh/netd/magicsock.go:734-749,970-1002` | 保留已有直连阻断，补足其他发现路径 |
| UDP/WSS Relay | `mesh/netd/magicsock.go:3464-3478` | 两者均可承载中继，分别受出站策略约束 |
| 本机控制面 | `mesh/netd/control_unix.go:52-57`、`mesh/netd/daemon_status.go:102-116,156-177` | 禁止暴露不需要的远端地址、票据和完整敏感投影 |
| PTY 信息 | `mesh/ptyhost/info.go:14-35,67-83`、`mesh/ptyhost/arbitration.go:127-135` | 按权限裁剪 opener、设备名称、路由和标识 |

**特别重要：省略字段无法清除已经保存的地址。**

`mesh/server/handlers_nodes.go:341-351` 和 `mesh/server/signal.go:510-525` 都在字段非 nil 时才更新 Endpoints、LANSubnets。

从普通模式切换到 Relay-Only，即便新客户端不再上报这些字段，服务器仍可能保留之前的数据。

应使用显式的 `privacyMode + revision` 状态变更事务，清空旧候选、缓存和服务端可见元数据，发布替换快照，关闭现有直连，并重新建立满足新模式的链路。

**另一个隐藏依赖是中继唤醒。** `mesh/netd/daemon.go:1480-1482,3389-3394` 当前打洞信令也负责唤醒 Relay。直接删除 punch 会影响中继可用性。需要独立的无地址 `relay_wake` 信令或由中继服务承担唤醒。

隐私承诺建议写明：

- 对端看不到本机 LAN/WAN 候选地址及未经允许的主机指纹。
- 中继和协调设施仍可能观察连接来源 IP。
- 持久设备身份意味着同一账号内的设备可关联。
- 进入同一 OS 用户的远端 shell 后，AirTTY 无法提供该用户权限范围之外的隔离保证。
- 已经送达对端的信息无法追溯擦除。

---

### P0-15　P2-09 去账号键必须和 Mesh 依赖绑定同时完成

此次没有发现理由推翻 P2-09 的按需拉取模型。需要替换的是连接所有者。

**证据**

- `mesh/netd/connsvc_hooks.go:25-64,102-124`，每次调用动态取得 daemon。
- `mesh/connsvc/http_plan_ticket.go:40-71`，原生 Mesh PTY 等路径可以没有 `sshBusiness`。
- `mesh/connsvc/tickets.go:47-78,90-117`，ticket 生命周期来自 Service，消费时只有存在 business 才向 owner 登记。
- `mesh/connsvc/business.go:35-53,149-193`，切号推进全局代次并断开对应池。
- `mesh/conn/planner.go:166-196`，经过 Mesh 的业务可能最终表现为 `RouteJump`。
- `mesh/connsvc/maintenance_mesh.go:34-69`，转发服务持续使用 Service hooks。
- `mesh/netd/resumable_leg.go:21-50`，续接会重新取得当前 peer。
- `mesh/connsvc/stream_pty_peer.go:331-375`，PTY 续接会重新打开对端流。

**反例**

本机在 A 下规划了 Mesh→跳板→SSH 的业务，完成规划但尚未消费 ticket。随后切换 B。若只删除账号代次，旧业务可能通过动态 hooks 借 B 的网络继续执行。

**结构性修复**

由规划结果携带不可替换的内部网络依赖。

```text
ConnectionScope
  ├─ Local(LocalHostID)
  └─ Mesh(MeshPrincipal, OnlineSessionID, NetworkDependency)
```

使用同一套 Pool、flight 和业务所有权实现。任何一跳依赖 Mesh，整个依赖链都归对应上线所有者。判定依据是完整路径依赖，禁止仅依赖最终 `RouteKind`。

| 业务 | 登录切换行为 | SSH 取材 |
|---|---|---|
| 本机直连 SSH、纯 SSH 跳板 | 连续 | 允许 |
| 本机发起 HOST_SSH、SUBNET_TCP 后完成 SSH 握手 | 关闭旧上线依赖 | 允许定向取材 |
| Mesh 作为任意 SSH 跳板 | 关闭整条依赖链 | 允许定向取材 |
| 原生 Mesh PTY/SFTP/metrics | 关闭 | 禁止取材 |
| 入站 peer、guest、远端触发的操作 | 撤销对应访问 | 禁止取材和借本机池 |

**必须保留的 P2-09 保障**

- `mesh/sshcore/pool_scope.go:16-68,136-162` 的 ConnKey、作用域代次、BusinessOwner 及资源登记。
- `mesh/sshcore/pool_ops.go:18-41` 的可证明身份和声明一致性恢复。
- `mesh/sshcore/pool_retire.go:19-60` 的记录修订顺序、完整跳板退役。
- `mesh/sshcore/auth_identity_master.go:24-36`、`mesh/connsvc/openssh_runtime.go:52-99` 的 OpenSSH master、helper 和外部作用域绑定。
- `mesh/conn/prompt_events.go:97-138` 的 provider 参与者、来源固定和取消语义。
- `mesh/connsvc/http_events.go:162-171` 的实例身份。
- `Core/Connection/AirTTYProviderEvents.swift:73-104,295-344` 的请求、端点、角色、修订、材料种类和在途资格。
- `Core/Connection/AirTTYCredentialBinding+Snapshots.swift:150-198` 的完整目标与父链绑定。

App 的 `AirTTY-Instance` 继续作为定向 provider 的身份，不能简化为“当前活跃 App”。本机 provider 可以长期登记，每次 flight 再绑定不可变的本机或 Mesh 业务作用域。

`App/macOS/Mesh/MeshDaemonController.swift:56-60` 和 `Core/Connection/AirTTYCredentialBinding.swift:173-179` 的全局 `switchAccount` 必须同步替换。

此外，建议将 `mesh/conn/trust_name.go:43-70` 的 Mesh 信任别名扩展到稳定的服务端身份及目标设备身份域。信任记录不随普通重登删除，旧上线业务也不能借新登录继续取材。

---

### P0-16　P3-04 必须绑定审批投递资格，不能仅绑定长期 NodeID

**证据**

- `docs/TASKS.md:64` 已明确 A→B→A 不恢复旧审批投递。
- `docs/PLAN.md:311,326-328` 与 `docs/TASKS.md:178-182` 对审批实际 Broker 和目标节点的描述仍有差异。
- `mesh/server/handlers_inbox.go:589-597,791-803,879-889,1029-1035`，审批和命令围绕用户、节点、状态及到期时间查询和更新。
- `mesh/netd/agent_broker_control.go:705-727`，本机控制入口接收决定并调用 Broker。
- `mesh/agent/broker.go:570-619`，`Resolve` 根据 ApprovalID、待决状态和期限提交。
- `mesh/agent/broker.go:621-634`，决定还可能产生工作区级授权。

**反例**

A 账号的审批已经送到手机，Mac 登出后本机审批继续存在。切回 A 时因为 NodeID、ApprovalID 和 Broker 尚未变化，旧决定可能再次找到同一待决对象。若允许工作区范围决定，还可能影响后续审批。

这是 P3-04 接线前必须处理的协议风险，不代表现有手机审批链已经完整接通。

**修复**

本机 Approval 归 Broker，远程投递是其可撤销子对象。

```text
ApprovalDelivery
  deliveryID
  brokerHostID
  brokerOnlineSessionID
  approvalID
  attemptID
  actionDigest
  recipientDeviceID
  recipientOnlineSessionID
  allowedDecisionScope
  expiresAt
```

- 本机 Broker 独占最终决定。
- 宿主下线关闭对应 Delivery，本机 Pending 保留。
- 服务端同步取消未处理投递、待发命令、重投和推送任务。
- 决定必须携带原 Delivery 的完整绑定。
- Broker 在同一提交边界验证 Delivery 有效性并完成 Resolve。
- 同意一次不能升级为工作区授权。
- 重新上线如需再次授权，必须创建新的 Delivery。
- 已送达通知的清除只能尽力完成。

`OnlineSessionID`、可信 Broker 身份与 `CloseDelivery` 必须在 ACC M0 预留，具体手机审批功能留给 P3-04。

---

## 三、P1 重要设计缺陷

### P1-01　60 秒确认窗口与现有超时协议不兼容

当前超时并非统一为十秒。

| 层次 | 当前行为 | 证据 |
|---|---|---|
| 入站首行读取 | 10 秒，读完清除 | `mesh/netd/inbound_streams.go:77-86` |
| QUIC 开流 | 8 秒 | `mesh/netd/peer_stream_open.go:187-189` |
| 业务开流请求与响应 | 12 秒 | `mesh/netd/peer_stream_open.go:212-233` |
| 对端 Hello | 12 秒 | `mesh/connsvc/peer_control.go:138-155` |
| PTYCtrl 客户端 | 30 秒 | `mesh/connsvc/http_pty_sessions.go:121-145` |
| PTYCtrl 服务端读取 | 30 秒或票据更早到期 | `mesh/netd/pty_inbound.go:294-310` |
| 可续接后端单次重拨 | 5 秒 | `mesh/netd/resumable_leg.go:48-51` |
| QUIC idle / keepalive | 180 秒 / 15 秒 | `mesh/netd/daemon.go:344-366` |

直接阻塞 `authorizeInboundStream()` 等待用户点击，客户端大概率先超时，然后重拨产生第二个弹窗。

**推荐协议**

在业务开流前增加独立的访问请求流程，复用现有版本化协议体系。

```text
RequestAccess
    → Pending(requestID, deadline)
    → Allowed(accessID) | Denied | Expired | Cancelled

OpenStream(accessID, resource, operation)
```

- Pending 队列由 LocalHost.RemoteAccess 独占，Swift 只订阅、展示、提交决定。
- 60 秒从首次有效请求起算，重连和重复请求不延长。
- 去重键包含双方上线、对端身份、Grant、逻辑访问、资源及能力集合。
- 同一用户动作产生的相关流可以合并展示，新增权限不可静默加入已确认集合。
- 已验证远端才可进入确认队列。按远端设备、授权来源和宿主整体设置并发上限及拒绝冷却。
- 同一时刻只展示一个交互窗口，其余请求排队并保持原截止时间。
- 自动监控、预热、后台重试禁止主动触发确认弹窗。
- 无可用确认界面时立即返回 `interactionUnavailable`。网络状态正常时，客户端不应等待无意义的 60 秒。
- 拒绝、过期、下线后清除请求，迟到决定无效。

“允许一次”建议绑定一次逻辑 AccessID。相同授权、相同资源、相同上线内的物理链路重建可续接。新工作、新目标或新的上线必须重新裁定。

“始终允许这台设备”建议仅对自己的已批准设备开放，稳定键为：

```text
MeshPrincipal
+ HostDeviceIdentity
+ PeerNodeID
+ PeerKeyFingerprint
+ Capability
+ ResourceConstraint
```

若允许外部访客持久确认，必须额外绑定 ShareID 和接收方关系，不能跨共享生效。

---

### P1-02　MaxSessions 同时存在三种计数含义

`mesh/netd/inbound_grants.go:83-110` 按 Grant 下的活跃流数量限制。

`mesh/ptyhost/budget.go:136-153` 另有持久 PTY 数量限制和每共享八项的资源保护。

`mesh/ptyhost/ctrl.go:49-78` 又允许创建无初始流的托管会话。

`mesh/netd/resumable_session.go:252-275` 在断流后保留后端，默认保留时间见 `mesh/netd/resumable_manager.go:21`。

结果是单个窗口可能因为 Hello、控制、监控及主流而耗尽配额。另一方面，无流托管工作又可能不占流配额。

**建议冻结为四个独立概念。**

| 产品字段 | 权威所有者 | 计数规则 |
|---|---|---|
| 领取次数 | 服务端 Share | 成功新增接收方关系才计数 |
| 同时访问数 | 宿主 RemoteAccess | 每个实际逻辑访问占一个名额 |
| 托管工作数 | 宿主工作管理器 | 包含后台 shell、待启动及未结束工作 |
| 技术资源上限 | 宿主资源管理器 | 流、ring 内存、连接等，独立于产品配额 |

建议把“同时会话数”在产品中改为“同时访问数”，同一个逻辑访问下的 Hello、控制流、附着迁移不重复占位。多台设备分别占位，仍可续接的后端继续占位。

配额预留、创建失败释放、撤销释放均由同一个逻辑所有者负责。

---

### P1-03　延长有效期目前无法让已存在的工作按新期限连续运行

**证据**

- `mesh/server/server.go:818-848`，票据到期时间取票据 TTL 和 Grant 到期时间的较早值。
- `mesh/netd/inbound_stream_auth.go:89-96`，过期票据不会因为目录延期而重新有效。
- `mesh/ptyhost/caller.go:52-64`，会话期限取票据和目录的较早值。
- `mesh/ptyhost/info.go:173-208`，`UpdateShare` 只缩短期限，并明确不允许延长 shell 生命周期。
- `mesh/netd/pty_inbound.go:70-98`，获取已知期限后可能停止跟踪。

当前实现还有一个更直接的产品问题。一个长期有效甚至永不过期的共享，访客创建的 shell 仍可能受到短期票据 TTL 限制。

**修复**

分开授权期限与认证凭据期限。

- `Share.expiresAt` 为长期授权期限的权威来源。
- `Grant` 保存接收方关系和独立限制，明确是否继承 Share 新期限。
- 短期访问证明只负责认证与在线续约，不直接决定托管 shell 的产品寿命。
- 延长通过服务端事务推进授权修订。宿主收到有效新状态后，由同一个长期访问所有者更新期限。
- 已经结束的工作不会因延期复活。
- 到期和撤销有明确优先级，撤销终态禁止被延长覆盖。

建议到期前延期允许活跃工作继续。到期后创建新授权。

---

### P1-04　现有目录只能表达一个节点上的一份共享

`mesh/server/server.go:1014-1038,1063-1080` 按节点去重，选择一个 Grant。`mesh/server/server.go:957-989` 也在找到一条活跃共享后返回。

`mesh/netd/peer_stream_open.go:101-135` 用节点目录里的单一 GrantTicket 填充请求，`mesh/netd/inbound_device_removal.go:122-133` 同样按节点 ID 建表。

当同一 Mac 分别共享两个终端，再额外授予文件能力时，协议无法完整表示这些权限。撤销其中一份还可能导致剩余授权在目录上消失或被错误切换。

需要分开：

```text
PeerDirectory[Principal, NodeID]
AccessDirectory[Principal, ShareID, GrantID, Resource]
```

节点负责身份和路由，业务明确选择授权来源。禁止将多份 Grant 合并为没有来源的布尔权限并集。

---

### P1-05　存量身份迁移、节点配额与删除预检没有闭合

**身份库主键**

`mesh/netd/daemon.go:2283-2305` 目前规范化 URL，`mesh/netd/daemon.go:2699-2718` 保存服务器公钥。两者需要分开处理。

建议采用：

```text
ServerIdentity = stableServerID + pinnedTrustRoot
MeshPrincipal  = ServerIdentity + immutableUserID
```

服务器暂时没有独立稳定 ID 时，可以使用受信服务器公钥指纹建立身份域，并预留可信换钥迁移。

- URL 标准化处理 scheme、主机名大小写、默认端口、尾斜杠及服务路径。
- URL 只负责定位。换域名须验证仍是原身份域。
- 同 URL 重建且公钥变化，禁止自动复用原凭据和设备身份。
- 用户改名不影响 userID。
- 设备显示名称必须属于设备记录，不能只放在登出时清空的会话文件中。

**旧身份迁移**

推荐由用户选择一次性经验证的原位迁移。

1. 读取旧 `identity.json`，作为待归属记录隔离保存。
2. 通过原服务器和已认证账号验证旧 NodeID、公钥、账号归属。
3. 已验证的旧设备允许迁入身份库，保留原有共享和配额。
4. 若必须消除旧确定性 NodeID 的关联性，提供服务端原子身份替换，迁移共享、批准状态和配额，永久退役旧身份。
5. 无法证明归属时不得自动认领、删除或复制给多个账号。

配额沿用 `mesh/server/handlers_nodes.go:464-486` 中用户数和 License 两个上限，但原位迁移通过已验证旧身份实现净零替换，删除所有 machineID 例外。

**删除预检**

`mesh/server/handlers_nodes.go:801-835` 当前直接删除。建议新增带版本的移除计划，至少列出：

- 被移除设备及对应密钥指纹。
- 将失效的发出共享、领取人数、当前访问数。
- 被中断的活动会话和依赖后端。
- 将保留的本机工作。
- 接收方账号仍可通过其他设备使用的账号级授权。
- 无法验证实时人数时显示“未知”。

提交时验证影响集合版本。发生影响变化返回 `impactChanged` 并重新确认。

---

### P1-06　Swift 目录、历史和凭据绑定必须一起迁移

**最新基线已收敛的部分**

- `App/macOS/App/AppModel+SessionManagement.swift:196-205,219-227` 已使用统一控制恢复决策。
- `Core/Terminal/TerminalCheckpoint.swift:343-368` 已处理确认控制权、未确认状态、宿主退出和 daemon 重启。
- `Core/Terminal/TerminalCheckpointAuthority.swift:248-278` 已提供原子终态保存资格。
- `Core/Terminal/TerminalSessionEventHandler.swift:439-479` 已将最终保存结算放到 `.ended` 发布之前。
- `mesh/ptyhost/size.go:185-225,238-264` 已统一尺寸意图和 shell 替换时的尺寸提交。

这些不再列为 v2 遗留缺陷。

**仍存在的 ACC 迁移问题**

- `App/macOS/App/AppModel+TerminalColdRestore.swift:13-24,259-298,345-391`，恢复、布局和清理依赖账号，登出会清空本机工作。
- `App/macOS/App/AppModel+SessionDirectory.swift:95-113,160-173,193-201`，目录要求已登录，且当前跳过共享节点。
- `Core/Terminal/TerminalSessionDirectory.swift:17-22,50-57,121-143`，依赖账号、opener.kind 和粗粒度角色决定可见性与操作。
- `Core/Terminal/TerminalCheckpoint.swift:319-339`，持久化要求当前账号和宿主节点字段。
- `Core/Terminal/TerminalCheckpointLifecycle.swift:24-42,181-197`，`staleWrite` 保护真实文件版本、删除和迁移。
- `App/macOS/App/AppModel+MeshServerSync.swift:14-30,176-205`，记录 ID 按 nodeID 生成，删除同步节点还会触发异步历史及主机清理。

**修复**

目录和存档使用稳定的本机工作身份，远端投影独立绑定当前 `MeshPrincipal + OnlineSessionID`。

保留 `TerminalCheckpointAuthority`、保存序号、真实文件版本、删除 fence、终态保存、真实 PTY、shell generation 和 `staleWrite`。删除账号作为本机工作所有者的前提时，禁止整体删除这些机制。

单会话共享还要求 Swift 的操作列表直接消费宿主提供的有效资源权限。不能继续根据“访客创建”“当前控制者”推断管理能力。

同步侧继续保留 `App/macOS/Snippets/SnippetMeshSyncService.swift:55-69` 和 `App/iOS/Cockpit/MobileSnippetAccountJournal.swift:63-80` 的来源隔离及显式导入保障。

---

### P1-07　里程碑当前顺序存在真实的交付死锁

`docs/design/mesh-membership.md:103-114` 将授权弹窗放在 M1 和 M4，统一能力表的接收方实现又延至 M5。

这会造成三类中间版本：

- 三档默认询问已开启，但没有可用的确认界面。
- RemoteAccess 已经接管入口，却还没有独立上线所有者。
- 新权限已经产生，但旧 iPhone、旧服务端仍按 PTY 布尔值解释。

必须在 M0 冻结升级方案，在 M1 交付完整的宿主授权纵向流程。下面给出修订路线。

---

## 四、P2 与边界补充

| 项目 | 建议 |
|---|---|
| 访问记录 | 记录实际已验证主体、资源、能力、允许来源、开始结束、撤权原因。禁止记录终端内容、凭据、原始共享码及完整票据 |
| 设备显示名 | `mesh/netd/pty_inbound.go:21-38`、`mesh/ptyhost/attach.go:249-265` 接受请求中的 DeviceName。确认弹窗必须使用已验证目录主体，客户端名称只能作为辅助展示 |
| 关闭裁定 | 保留 `mesh/ptyhost/close_verdict.go:119-186` 的幂等及有限保留机制。远端裁定隔离到 AccessID，本机裁定保持稳定 |
| 链路替换 | `mesh/ptyhost/attach_leg.go:12-37` 的替换键加入远端访问身份，避免同设备不同共享的附着相互替换 |
| 网络事件回放 | `mesh/connsvc/events.go:128-138,192-215` 当前按服务 epoch 回放。网络投影增加上线域，旧上线事件不能进入新投影 |
| 旧设备隐藏 | `App/macOS/Mesh/MeshDaemonController+SnapshotSync.swift:46-68` 仍按主机名或设备显示名判定旧本机节点。随机设备身份落地后删除该推断 |
| 访问断开 | 区分“立即断开本次访问”和“撤销长期授权”。前者需要明确允许重新申请的条件 |
| 进程终止保证 | `mesh/ptyhost/process_unix.go:164-188` 当前处理进程和进程组。不能据此承诺任意脱离进程组的所有子进程均被消灭 |
| 单卡返工纪律 | 若第二轮仍出现跨层状态不同步或逐窗口授权遗漏，停止追加检查，回到状态所有者和提交边界重新设计 |

### 隐私 P0-5 的独立归属

建议保持独立卡，并将接口依赖在 M0 冻结。

已核实：

- `mesh/connsvc/preferences.go:28-40`，支持绕过时默认开启。
- `mesh/netd/conn_preferences.go:8-28,31-57`，全局偏好直接作用于 Mesh socket、信令及中继重连。
- `mesh/netd/daemon.go:2343-2345`，协调服务 HTTP 同样使用绕过策略。
- `mesh/netd/magicsock_startup.go:81-87`，WSS Relay 使用全局绕过。
- `mesh/netd/magicsock.go:525-541`，存在自动停止绕过并切回普通路由的路径。
- `mesh/conn/bypass/bypass.go:36-42,925-971,1104-1122,1169-1174`，公共 DNS 兜底和普通拨号回落。

ACC 只依赖按目的分类的出站接口。

```text
EgressPurpose =
    directSSH
  | meshPeer
  | coordination
  | relayUDP
  | relayWSS
  | stun
  | dns
```

独立 P0-5 卡负责具体策略、严格失败模式、公共 DNS 同意、单 socket 绑定和回落行为。

ACC 负责运行时生命周期、Relay-Only 的禁止直连约束和消费出站策略。两卡不得分别实现自己的 `refreshMeshBypass()`。共享接线文件安排串行交接。

若“物理 IP 不能暴露给非预期第三方”为硬要求，P0-5 也必须进入专项发布阻断门。

---

## 五、需要用户拍板的产品决策

以下只列 v3 尚未确定的后果，不重新讨论已确认的本机优先、持久设备身份和 M6 进程拆分。

| # | 决策 | 推荐方案 | 理由 |
|---|---|---|---|
| 1 | 查看状态默认值 | **默认禁止，明确开启** | 与隐私 P0-4 一致，避免静默上传 |
| 2 | 本机三档设置的作用域 | 全局安全上限 + 每个账号的明确开放许可 | 防止换号后新账号自动获得以前开放的能力 |
| 3 | “始终允许这台设备” | 初版仅自己的已批准设备 | 避免确认跨共享扩张 |
| 4 | “允许一次” | 单个逻辑访问，相同目标允许短时链路续接 | 避免每条流弹窗，也避免整连接无限授权 |
| 5 | 锁屏、App 未运行、无 GUI | 无可用确认界面立即拒绝；已明确持久许可按策略执行 | 避免长期超时及无人确认时放行 |
| 6 | Mac 下线后的外部 guest shell | **立即终止** | 长期授权保留，具体执行依赖本次授权 |
| 7 | 自己设备远程创建的 shell | 作为独立本机工作保留，创建时明确告知 | 保证跨设备工作连续 |
| 8 | 单会话只看历史 | 默认仅共享开始后的内容，当前画面单独确认 | 避免历史泄露 |
| 9 | 单会话可操作 | 主人优先，访客请求控制，主人可以随时收回 | 避免访客强制接管 |
| 10 | 单会话管理能力 | 初版禁止访客结束、改名、分屏创建和再共享 | 保护原始工作与作用域 |
| 11 | 可操作 shell 的安全承诺 | 明确披露具备该 shell 的实际 OS 权限 | 避免建立虚假的文件隔离承诺 |
| 12 | 局域网能力 | 默认排除宿主自身地址，显式选择网段及端口 | 防止绕过独立宿主能力 |
| 13 | 同时会话数 | 按整个 Share 的逻辑访问计数，同账号多设备分别占位 | 口径清晰，避免按流计数 |
| 14 | 领取次数 | 每个接收方账号首次领取计一次，重复领取幂等 | 避免误耗配额 |
| 15 | 单人撤销 | 原共享码不可再次领取，主人明确恢复才可使用 | 符合用户对撤销的理解 |
| 16 | 授权延长 | 到期前允许活跃访问延续，到期后重新授权 | 避免短期票据决定工作寿命 |
| 17 | 协调服务器断联 | 新访问拒绝，既有远端访问在短且明确的检测期限内关闸 | 消除离线票据脑裂 |
| 18 | Relay-Only | 显式隐私模式，允许合规 UDP/WSS 中继，禁止直连降级 | 平衡隐私和可用性 |
| 19 | 公共 STUN 与端口映射 | 默认关闭，分别明确开启，禁止永久映射回退 | 与隐私审计一致 |
| 20 | 存量确定性 NodeID | 已验证旧身份原位迁入，提供原子随机化迁移 | 避免共享和配额损失 |
| 21 | 远端设备移除 | 服务端立即永久退役，本机下次获得可信结果时擦除 | 正确处理离线设备 |
| 22 | 最后一台已批准设备丢失 | 强认证恢复流程，不能退回普通登录自动批准 | 保证新设备审批有效 |
| 23 | 接收的共享归属 | 账号级领取，每台设备独立取得本次访问资格 | 保留跨设备使用体验，移除设备不会误删其他设备授权 |
| 24 | Mesh 历史 | 明确允许持久化的历史按来源保存，跨账号隔离，guest 默认禁止存档 | 避免本机迁移扩大远端内容可见性 |

建议优先拍板 **1、6、8–11、17、18、20、22**。这些决定会直接改变接口、存储和授权状态机。

---

## 六、修订后的里程碑及拆卡方案

### 6.1 推荐路线

| 里程碑 | 完整交付 | 必须删除或替换 |
|---|---|---|
| **M0 契约冻结** | 身份域、上线代次、资源授权、撤权边界、授权确认、升级、迁移及隐私契约 | 冲突的规范与旧验收要求 |
| **M1 宿主与远端准入** | LocalHost、RemoteAccess、可关闭的上线访问根、全部入站接管、本机控制租约、能力三档、确认协议及最小可用 Mac 确认界面、P0-3 | Caller 自报、空账号通配、授权散落、网络层关闭宿主、PTY/SFTP 共用授权 |
| **M2 身份与在线** | 身份库、服务器设备注册与退役、上线状态机、MeshRuntime、初始权威授权同步、P0-1、P0-4 的随机设备身份及显式能力 | 旧身份创建、machineID 继承、双份凭据、全局可变 Mesh session、离线探测 |
| **M3 连接作用域** | 本机长期池、Mesh 作用域、全路径固定网络依赖、provider 和 OpenSSH 同步迁移 | 全局 AdvanceAccount、动态 current()、原生 Mesh 无所有者票据 |
| **M4 本机数据与界面** | 存档、目录、布局、恢复、同步来源、访问指示、断开与移除确认、完整设备管理界面 | 本机账号键、全局封存、旧同步清理及设备名推断 |
| **M5 共享与账号安全** | 单会话和整机共享、多 Grant、领取、延长、配额、单人撤销、在线名单、历史记录、Logout All、账号安全、完整隐私模式 | 单节点单 Grant 投影、长期离线验票、流数配额、旧共享管理入口 |

**M6 保持原决策**，阶段 3 拆出直装版 meshd。MAS/iOS 使用相同契约的进程内实现。

#### 顺序上的三个调整

**第一，M1 先建立可关闭的访问根。**

`OnlineSessionID` 的类型、构造规则和关闭语义在 M0 冻结，M1 的 RemoteAccess 从第一天就要求该根存在。M2 将根的创建和持久化完整交给 MembershipSupervisor，并接管网络资源。

不允许 M1 临时用 userID 或 NodeID 代替上线身份。

**第二，确认界面提前到 M1。**

M0 完成使用流程和原型审批。M1 实现最小可用的授权弹窗、拒绝、超时和取消闭环。M4 完成入口、布局、设置与管理界面的整合。

如果原型尚未批准，M1 可先完成内部接口及测试，但不能向用户开放“每次询问”档位，也不能以静默允许替代。

**第三，P0-1 一次性放入 M2。**

不建议 M1 只翻转一次默认值，M2 再重新迁移所有 worker。M2 完整接管创建、唤醒、关闭、映射租约及偏好默认值。M1 先解决 Broker 随 Mesh 启动的隐藏依赖。

Relay-Only 作为 **M2-R 独立子卡**，依赖 Runtime 和服务端策略契约，完成之后再公开隐私模式入口。禁止等到 M5 才设计 wire 和服务端投影。

M1–M3 中间提交允许内部集成验证，不应作为已满足全部 ACC 安全承诺的独立发布版本。

---

### 6.2 M0 必须修改的既有契约

| 文档 | 必须修订的位置与内容 |
|---|---|
| `docs/PLAN.md:52-63,311,326-328,435-436` | 明确 LocalHost、MeshRuntime、审批实际 Broker、共享暂停和下线工作生死 |
| `docs/TASKS.md:58,64,178-182` | 补 ACC 与 P3-04 原语依赖，统一 Broker 目标描述 |
| `docs/cards/P2-00-interface.md:649-667,681-686` | 去掉本机存档要求已登录及登出删除本机存档 |
| `docs/cards/P2-00-interface.md:819-821` | 将工作归属、单会话共享、管理权限和访问来源拆开 |
| `docs/cards/P2-00-interface.md:990,1596-1602,1624-1634` | 新本机身份、远端上线代次及租约持久化规则 |
| `docs/cards/P2-00-interface.md:1984-2008` | 保留唯一存档授权状态机及原子撤权，调整适用范围 |
| `docs/cards/P2-09-pull-contract.md:13-27,30-43,59-65` | 用类型化连接所有者替换账号域，保留两个提交边界及定向凭据 |
| `docs/cards/P2-09-pull-contract.md:70-78,84-88` | 新旧版本握手、未登录直连行为、验收门 |
| `docs/cards/P2-11-interface.md:44-54,90-104` | 扩展最低版本、对端能力、授权请求与拒绝、旧端互通矩阵 |
| `docs/design/mesh-membership.md:68-86,90-114` | 统一生命周期、默认值、里程碑及删除清单 |
| `docs/design/isolation-privacy-audit-20261225.md:88-94` | 确认合流归属，P0-3 并入 ACC，P0-5 保持独立 |

### 6.3 新增 `ACC-00-interface.md` 必须冻结的内容

#### A. 身份与持久化

- `LocalHostID`、`ServerIdentity`、`MeshPrincipal`、`DeviceIdentity`、`OnlineSessionID`、`AccessID`。
- `DeviceIdentity` 的密钥引用、设备代次、退役状态。
- 唯一存储所有者、持久化 schema version、原子提交标志与操作幂等 ID。
- 存量身份、旧偏好、票据、控制租约和存档迁移规则。
- 跨服务器同 UID、同 URL 换服、账号改名及可信换钥。

#### B. 授权协议

- `VerifiedPeer`、`AccessSubject`、`ResourceRef`、`CapabilitySet`、`ResourceConstraints`。
- 创建权限和操作已有会话权限分别定义。
- `AccessRequest`、`AccessDecision`、`AccessRecord`、`BackendKey`。
- `Share`、`ShareRecipient`、`Grant` 与授权修订。
- 领取、延期、移除预检、断开、单人撤销和整共享撤销的事务语义。
- 待确认队列的去重、取消、超时、重连、身份展示及一次许可范围。

#### C. 版本化 wire

当前 `mesh/proto/control_protocol.go:11-15,32-34` 的本机控制协议为 2.0，对端协议为 1.0。

建议使用不兼容的新主版本，本机 3.0、对端 2.0，协调服务另有 ACC 能力及最低版本协商。具体版本号由接口卡统一分配。

| 新旧组合 | 必须行为 |
|---|---|
| 旧 App → 新 netd | `upgradeRequired(app)`，副作用前失败 |
| 新 App → 旧 netd | `upgradeRequired(localNetd)` |
| 旧 iPhone → 新 Mac | 拒绝新授权业务，不降级为旧 PTY 布尔值 |
| 新 iPhone → 旧 Mac | `upgradeRequired(peerNetd)` |
| 新客户端 → 旧服务器 | 本机工作正常，ACC 远端功能明确要求升级 |
| 旧客户端 → 新服务器 | 不得通过旧接口绕过新版审批和授权 |
| MAS/iOS 不支持的宿主能力 | 返回明确的不支持，不展示可执行入口 |

`docs/cards/P2-11-interface.md:96` 已明确旧对端会忽略未知 JSON 字段，因此仅增加 `readOnly`、`onlineSessionID` 等字段不能解决兼容问题。

建议冻结新增错误语义：

```text
offline
onlineSessionClosed
authorizationUnavailable
authorizationStale
devicePendingApproval
deviceRemoved
accessDenied
accessRevoked
grantExpired
resourceScopeMismatch
confirmationPending
confirmationExpired
interactionUnavailable
accessLimitReached
resumeUnavailable
impactChanged
privacyModeConflict
upgradeRequired
```

统一映射 Go、Swift、本机 HTTP、peer 流、信令及服务端响应，明确哪些允许重试。拒绝、撤销、移除、作用域变化不得自动重建工作或循环弹窗。

#### D. 隐私与网络

- `PrivacyMode` 和 DirectOnly 互斥规则。
- `EgressPurpose` 及独立 P0-5 接口。
- 不同模式允许创建的 socket、发现 worker、候选和中继。
- 服务端按查看方生成的 NodeInfo、metrics、PTY 信息投影。
- 映射器的终止、有限租约和删除失败行为。

#### E. P2-09、存档和 P3-04

- `ConnectionScope`、provider 参与资格及所有权失效。
- 本机与远端控制租约持久化差异。
- 存档授权、删除 fence、终态提交与 shellGeneration 保留。
- 审批 `DeliveryID`、双方上线绑定、关闭和迟到决定拒绝。

---

### 6.4 M0 无文件冲突子卡建议

这是建议的文件归属方案，未实际创建任务卡或派发代理。

| 子卡 | 独占文件集合 | 必须完成或删除 |
|---|---|---|
| ACC-00-A 验收规格 | `docs/PLAN.md`、`docs/TASKS.md` | 删除账号拥有本机工作、审批目标不一致的旧描述 |
| ACC-00-B 终端契约 | `docs/cards/P2-00-interface.md` | 删除本机账号前提，保留终态、控制权、尺寸及存档保障 |
| ACC-00-C 连接与兼容 | `docs/cards/P2-09-pull-contract.md`、`docs/cards/P2-11-interface.md` | 替换全局账号代次及旧 peer 兼容假设 |
| ACC-00-D 产品语义 | 两份指定的 `docs/design/` 设计文件 | 解决默认值、访客工作生死及隐私归属冲突 |
| ACC-00-E 主接口 | 新 `docs/cards/ACC-00-interface.md` | 汇总唯一接口定义、状态机、错误码和验收矩阵 |
| ACC-00-F Go wire | `mesh/proto/**`、新增 `mesh/conn/testdata/contract/acc/**` | 新类型、协议版本、golden、兼容矩阵，不保留旧授权降级 |
| ACC-00-G Swift wire | `Core/` 下新增 ACC 契约目录和对应测试 | 对齐 Go 类型、错误及投影，不复制服务端裁定 |
| ACC-00-H 原型 | 新 `docs/design/remote-access/**`、App 对应原型目录 | 完成确认、离线、撤销和移除影响说明，审批后才允许正式接线 |

顺序为 A–D 先完成规范收敛，E 冻结唯一接口，F/G 按同一份契约并行。H 可以在产品选择确定后并行准备。

现有大型协议文件，例如 `mesh/proto/models.go`，只允许 ACC-00-F 修改，后续实现卡不得分别添加字段。

---

### 6.5 M1 无文件冲突子卡建议

按职责划分为两批。公共类型先由 M0 冻结，涉及跨卡的旧入口迁移统一交给最后的装配卡。

| 子卡 | 独占文件或目录 | 必须删除的旧实现 |
|---|---|---|
| **ACC-01-A RemoteAccess** | 新 `mesh/remoteaccess/**` | 建立访问根、能力裁定、确认队列、配额及撤销提交，禁止生成另一份长期授权数据库 |
| **ACC-01-B PTY 宿主** | `mesh/ptyhost/**`，排除下行环境文件 | `Caller.Local`、`hostUserID` 空通配、`authorizeManage = authorizeView`、任意 observer 取得控制权、以 Grant 作为已有本机工作的归属 |
| **ACC-01-C P0-3 环境** | `mesh/ptyhost/env.go`、`launch.go`、`process_unix.go`、对应 Windows 进程环境文件、`mesh/netd/cmd/sshmon-netd/main.go` | 远端黑名单授权、宽松 UTF-8 判断、QUIC 环境继承 |
| **ACC-01-D 入站分派** | `mesh/netd/inbound_streams.go`、`inbound_stream_auth.go`、`inbound_stream_wire.go`、`inbound_peer_registry.go`、`inbound_grants.go`、`inbound_device_removal.go`、`pty_inbound.go` | 流级产品配额、旧分散授权、`terminateDisallowedBackends`、网络层 `ptyManager.CloseAll()` |
| **ACC-01-E 文件和隧道后端** | `mesh/netd/sftp.go`、`host_ssh.go`、`local_forwards_inbound.go`、`inbound_tcp_bridge.go`、`resumable_manager.go`、`resumable_session.go` 及服务端后端专属文件 | 仅凭 SessionID、公钥复用后端，重复能力判断，恢复失败自动建新后端 |
| **ACC-01-F 本机调用方** | `mesh/connsvc/http_pty_sessions.go`、`stream_pty_hosted.go`、`service.go`、`mesh/netd/connsvc_local_pty.go`、`agent_local_pty_control.go`、`agent_broker_control.go` | 默认 `Caller{Local:true}`、本机工作依赖 Mesh 身份、Broker 依赖当前节点 |
| **ACC-01-G 对端访问协议** | `mesh/connsvc/peer_control.go`、`stream_pty_peer.go` 及 peer 客户端文件，`mesh/netd/peer_stream_open.go`、`resumable_leg.go` | 单一 Grant 自动选取、业务请求承担 60 秒确认等待、拒绝后自动重试 |
| **ACC-01-H Swift 授权闭环** | 新 `Core/RemoteAccess/**`、新 `App/macOS/RemoteAccess/**` 和对应测试 | 删除旧的直接布尔授权入口，不新增只有提示文字的操作 |
| **ACC-01-I 最终装配** | `mesh/netd/daemon.go`、`daemon_startup.go`、`state_tx.go`、`connsvc_hooks.go`、`conn_runtime.go`、`mesh/conn/planner.go`、App 生命周期装配文件 | 删除旧调用链、全量关闭权限、PTY 与 SFTP 能力混用、Broker 随网络启动 |

**拆卡边界的补充约束**

1. B 和 C 以具体文件排除表划分，C 独占环境相关文件。
2. D 持有 SUBNET_TCP 的现行入口文件，E 通过新后端接口提供实际拨号和受限续接，禁止双方同时改 `inbound_streams.go`。
3. E 只管理入站后端，G 管理出站恢复，禁止两卡同时修改同一个 `resumable_*.go`。
4. `daemon.go`、`daemon_startup.go`、`connsvc_hooks.go` 只由 I 装配。M2、M3 改这些文件必须等待 M1 对应卡交接。
5. Go 与 Swift 的跨语言协议文件由 M0 接口卡统一冻结。M1 需要改契约时退回接口卡。
6. 现有测试文件按生产文件归属分配，新测试按子卡独立命名。由装配卡独占跨模块集成测试及总删除检查。
7. 确认界面必须完成原型审批再正式接线。验收 M1 时不能遗留一个无人消费的确认队列。

涉及多个旧类型同时删除的迁移，建议按同一集成批次验收，禁止将临时兼容入口带入下一里程碑。

---

### 6.6 M0 必须提前冻结的确定性验收矩阵

以下是后续实现的验收要求，本次只读审查未执行。

| 场景 | 必须证明 |
|---|---|
| A→B→A | 同一 DeviceIdentity，新 OnlineSessionID，所有旧远端访问失效 |
| 本机离线工作 | 零 Mesh listener、零 LAN 信标、零 STUN、零路由器映射，本机 PTY/SSH/审批可用 |
| 切换策略 | 关闭 PTY、SFTP 或网段能力，只终止依赖该权限的资源 |
| 撤销期间冻结 PTY 创建、输入、尺寸、控制与关闭 | 解除屏障后无旧访问新副作用 |
| 撤销期间冻结 SFTP 创建、TCP 拨号、登记和恢复 | 无迟到可用后端，无错误目标复用 |
| 只看访客 | 全部输入、控制、尺寸、关闭、创建、历史越界请求均被拒绝 |
| 两份共享指向同一设备 | 不覆盖、不混用，单人撤销不误杀其他有效授权 |
| 单人撤销后重新领取 | 不重新取得访问 |
| 授权延长 | 到期前合法延期连续，到期或撤销后不复活 |
| 超出撤销快照和本地缓存容量 | 被裁剪记录的旧凭据仍无法准入 |
| 服务器断联、LAN 可达 | 不接受失去权威依据的新访问，已有访问按承诺时限结束 |
| 设备移除及旧身份重新注册 | 原身份永久失效，新设备重新审批 |
| 待批准设备 | 无审批自身、改变安全策略、读取目录敏感数据的权限 |
| Logout All 与 refresh 并发 | 不产生有效旧凭据，WS、Relay、Watch、旧投递关闭 |
| 身份迁移及崩溃注入 | 不重复占配额，不丢原共享，不恢复已退出账号 |
| 60 秒确认 | 多流合并、拒绝不重试、无界面立即失败、迟到决定无效 |
| Relay-Only 模式切换 | 服务端旧候选被清除、无打洞、无直连降级、无元数据旁路 |
| 直连 SSH 与 Mesh 混合跳板 | 直连连续，所有 Mesh 依赖精确关闭，SSH 仍单次认证 |
| 入站 guest 与本机 provider | 零材料、零本机认证提示、零连接借用 |
| 存档与尺寸 | `staleWrite`、终态保存、控制租约、shellGeneration、outputSize 回归全部通过 |
| 手机审批迟到 | 旧决定无法提交，本机 Pending 继续存在 |
| 老客户端与老服务端 | 在副作用之前给出明确升级错误 |

最终门禁保留真实 SSH、真实 OpenSSH、Go race、跨语言 golden、材料扫描、iOS cbridge、真实进程测试及 direct/mas 双轨全量 PASS。网络隐私和映射释放还需独立的可观察网络证据，不能只根据配置值或模拟对象判定通过。

---

## 最终裁定

**允许进入 M0 契约修订，暂不批准派发 M1 实现卡。**

v3 的产品前提可以全部保留。下一版设计只需要围绕三个所有权问题收敛：

1. **设备身份负责长期识别，上线身份负责本次访问的生死。**
2. **LocalHost 持有工作，RemoteAccess 持有可以撤销的操作与资源。**
3. **服务端持有长期授权真相，宿主在明确的一致性期限内执行授权与撤销。**

这三条进入正式契约后，M1–M5 才有稳定的实现边界。M6 可以按原计划推进，无须成为当前安全修复的前置条件。