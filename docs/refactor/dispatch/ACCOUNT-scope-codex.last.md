## 一、从零开始的方案

1. **数据归属、执行位置、访问权限是三个独立维度。**
2. 本机用户拥有自己创建的本机 shell、Agent、运行上下文、待审批及本机历史。退出 Mesh 也应完整可用。
3. Mesh 账号拥有同步来的主机、账号关联的远端会话、存档、布局及共享关系。
4. 别人通过共享创建的会话受授权生命周期约束，即使进程运行在这台 Mac 上。
5. netd 独占进程与审批真相，App 展示本机状态和当前账号状态的组合。
6. 每次 Mesh 登录产生一个独立的访问生命周期，统一拥有入站连接、远程附着、共享授权和审批转发。
7. 切号先在本机关闭旧访问生命周期，再发布新账号。服务器离线不能阻止本机撤权。
8. 本机工作台保持原标签、分屏、焦点和内联审批，移除属于旧账号的内容。
9. B 的其他设备能否访问切号前的本机工作，需要明确授权规则。我建议默认不继承历史访问权限。
10. 手机审批是本机 Broker 授予的远程操作权限，撤销转发不撤销原审批。

## 二、对抗审查

### P0-1　`Logout` 没有结构性终止已建立的入站访问

**这是草案最关键的错误前提。**

- `mesh/netd/daemon.go:1329-1337`：`closeActiveConns()` 只遍历 `activeConns`。
- `mesh/netd/daemon_status.go:60-93`：入站连接另存于 `incomingConns`。
- `mesh/netd/inbound_streams.go:63-73,94-126`：入站流使用守护进程的 `d.ctx`，另有独立撤权登记。
- `mesh/netd/pty_inbound.go:274-318`：控制流在建立时解析一次 caller，后续循环复用。无票据的同账号调用不受票据到期检查影响。
- `mesh/ptyhost/ctrl.go:26-32,93-111`：该 caller 可以列出、重命名、终止会话。

**反例**：A 手机已经通过局域网直连附着，并保持控制流。Mac 登出 A 后，清空 peers 会阻止新的同账号认证，但已有流仍持有原身份和上下文。

`mesh/netd/state_tx.go:29-35` 确实还调用了 `AdvanceAccount`，但 `mesh/connsvc/business.go:35-53` 清理的是认证提供者和 SSH 连接池，没有关闭上述入站流。

这属于当前阶段的安全阻断项，不能等 P3-04。

### P0-2　旧共享授权也没有随账号关闭

`mesh/netd/daemon.go:2774` 调用 `syncGivenGrants("", nil)`。

但 `mesh/netd/inbound_grants.go:45-69,113-139` 做的是更新到期时间。空目录可能使已有流的到期计时器被取消，并未执行撤权。真正的撤权及托管终止在同文件 `236-269,287-294`。

另一个入口是 `mesh/netd/inbound_stream_auth.go:69-96`。验票检查签发者、调用设备、目标节点和有效期，没有将票据的 `OwnerUserID` 与当前登录账号比较。若切号后仍复用原节点身份和服务器验签密钥，旧票据存在重新进入的风险。

**要求**：旧账号下的共享流、共享托管进程和可续接后端必须纳入同一个撤权生命周期。

### P0-3　“本机托管”会把账号关联的远端会话一起带给 B

草案引用的 `session.go:15` 注释与实际实现不完全一致。

- `mesh/netd/agent_local_pty_control.go:32-59`：本机 caller 也携带当前登录用户 ID。
- `mesh/ptyhost/create.go:225-235`：只要 `UserID` 非空就设置 `shareScope=account`。
- `mesh/ptyhost/info.go:14-34`：本机创建同样写入 `hostUserID`。
- `mesh/connsvc/http_stream.go:119-129`、`mesh/connsvc/service.go:147-153`：本机 shell、OpenSSH 回退、SSHCore 远端 PTY 共用 Mac 的托管目录。
- `mesh/ptyhost/info.go:67-75,95-106`：本机 caller 可以列出其中仍存在的会话，包括名称、路由、服务器 ID 和标签。

更关键的是 `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionDirectory.swift:17-23`，目录直接用**当前账号**构造返回会话的 key。

因此，A 的账号关联远端会话只要仍留在托管目录，就可能被重新归入 B 的目录。至少会暴露会话元数据，完整重附着还受目标匹配等条件限制。

**不能用 `Local`、`shareScope`、托管节点或 Broker 所在位置单独判断数据归属。** 应在创建时确定资源归属，由所有者统一执行目录与访问隔离。

### P0-4　P3-04 只关闭转发器，无法撤销已经转发的审批

**这是未来设计阻断项，尚非今天已经接通的手机审批漏洞。**

我核实了当前 App、SSHMonKit、netd 和 mobile 中没有找到 ingest 调用或 `approval_decision` 消费路径。`mesh/netd/daemon.go:3324-3381` 的信令分派也没有该事件。

但服务器已有独立持久状态：

- `mesh/server/handlers_inbox.go:589-609`：按用户读取未过期审批和历史事件。
- 同文件 `791-804,846-867`：提交决定并生成下发命令。
- `mesh/server/handlers_auth.go:264-275`：登出只撤销 refresh token。

反例是 A 已收到审批，Mac 切到 B，A 手机仍可查询服务器留存的审批。再切回 A 后，旧决定还可能通过合法的同账号设备签名检查。

P3-04 必须同时定义以下行为：

- 转发记录绑定本次登录授权，A→B→A 也不能恢复旧授权。
- 服务端撤销待处理项、重投命令与后续投递，Broker 拒绝迟到决定。
- 撤销远程权限后，本机审批继续有效。
- 离线时立即保证旧决定不能在 Mac 生效。已经送达旧手机的内容无法保证立即消失，验收必须区分这两件事。

### P1-1　清掉本机标签不能降为 P2

这直接违反目标 2。

`App/macOS/App/AppModel+TerminalColdRestore.swift:345-375` 清空本机标签、会话注册表及选中状态。`App/macOS/Workbench/LocalPTYSession.swift:352-355` 还执行解绑和 detach。

而 `App/macOS/App/AppModel+SessionDirectory.swift:95-112,159-175` 的目录刷新和展示都要求有效登录。登出后未登录 B，目录甚至不能作为恢复入口。

此外，`AppModel+TerminalColdRestore.swift:258-270,383-392` 将本机标签一起写入账号布局，并在撤权时删除。

重新列出进程不能恢复原有分屏、焦点、标签身份及审批对应关系。**应在本阶段修复本机工作台连续性。**

### P1-2　账号同步来的主机仍可能残留

`App/macOS/App/AppModel+MeshServerSync.swift:225-254` 在登出时直接返回，只有信令连接成功后才清理消失的远程主机。

`App/macOS/Settings/Servers/ServerFleetWorkspaceView.swift:35-59` 直接从 `model.servers` 展示主机。

因此，登出或 B 信令尚未连通期间，A 的同步主机可能仍在界面中。账号隔离应在切换时同步生效，不能依赖下一次成功同步。

### P1-3　还需要证明 A→B 本身能够完成

`mesh/netd/daemon.go:2704-2731` 在节点注册成功前就已替换并保存登录状态。`2848-2853,2870-2889` 使用现有节点 ID 注册。

`mesh/server/handlers_nodes.go:278-285` 明确拒绝已有节点被另一个用户注册。

在同一服务器、原节点仍属于 A 的条件下，B 可能出现认证成功、节点注册失败的半登录状态。草案需要明确本机稳定身份和 Mesh 账号节点身份各自的生命周期。

### P2　规格中还有一处归属矛盾

`docs/refactor/PLAN.md:311,324,328` 同时规定独立的 `brokerNodeID`、远端 hook 回到本机 Broker，以及决定发往运行 Agent 的节点。

远端零安装场景下，两者不是同一节点。P3-04 应统一以实际 Broker 为决定目标，并保留执行位置和资源归属信息。

## 三、结论

**修改后采纳。** 产品原则成立，现有撤权实现与草案的验收范围不足。

| 草案决策 | 审查结论 |
|---|---|
| 废弃 `account-seal-approvals` | 采纳。该分支 `WorkbenchBrokerCoordinator.swift:71-101` 清空投影后仍会全量拉取 Broker |
| 修改 PLAN 切号矩阵 | 采纳，补充资源归属、共享托管及本机工作连续性 |
| P3-04 增加跨设备审批验收 | 采纳，补充服务端已投递状态、迟到决定和 A→B→A |
| 清空本机标签记 BACKLOG P2 | 拒绝，属于 P1 |
| 现有 Logout 已保证跨设备撤权 | 拒绝，当前存在 P0 |

建议阶段 2 的确定性验收至少覆盖三组场景：

1. **旧设备已附着**：直连、中继、控制流、共享票据，切号后均不能继续读取、输入、管理或续接。
2. **本机正在工作**：保留原进程、标签、分屏、可写状态和待审批，未登录期间仍可完成审批。
3. **账号隔离**：A 的同步主机、远端托管目录、存档和布局在 B 离线登录及重启后均不可见。

核心修正是**让 Mesh 登录生命周期真正拥有全部跨设备权限，让本机工作拥有独立生命周期**。这能同时解决撤权遗漏和本机工作消失。

本次为只读静态审查，基于 `1bcfea8e` 及指定分支差异，未修改文件、未运行测试。