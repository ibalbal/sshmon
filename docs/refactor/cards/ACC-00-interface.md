# ACC-00-interface · 账号与远程访问专项主接口契约（已冻结，2026-12-26）

- **状态**：**已冻结（2026-12-26，Codex R3 签发 `APPROVE_FOR_M0`，见 [`dispatch/ACC-00-M0-review3-codex.last.md`](../dispatch/ACC-00-M0-review3-codex.last.md)）**。已闭环 R1（[`ACC-00-M0-review-codex.last.md`](../dispatch/ACC-00-M0-review-codex.last.md)）与 R2（[`ACC-00-M0-review2-codex.last.md`](../dispatch/ACC-00-M0-review2-codex.last.md)）全部阻断项，可正式进入 `ACC-00-F/G/H` 与后续里程碑。
- **依据**：[`design/mesh-membership.md`](../design/mesh-membership.md)（v4，2026-12-26 用户全部拍板 D1–D17，确认无外部存量用户）、[`design/isolation-privacy-audit-20261225.md`](../design/isolation-privacy-audit-20261225.md)（§5 归属）、[`dispatch/ACC-v3-design-codex.last.md`](../dispatch/ACC-v3-design-codex.last.md)、[`dispatch/ACC-v3-opus-vs-codex.last.md`](../dispatch/ACC-v3-opus-vs-codex.last.md)、[`P2-09-pull-contract.md`](P2-09-pull-contract.md)（ACC 附录）、[`P2-11-interface.md`](P2-11-interface.md)（补丁 G）。
- **唯一事实来源**：本文是 ACC 里程碑 M0–M6、独立加固卡 `HARD-P0-1a` / `HARD-P0-5` 的唯一跨语言接口依据。执行方不得自行新增 wire 字段、兼容降级分支或第二份状态写入者。
- **反补丁与并行纪律**：
  - 实现中若发现契约遗漏或矛盾，必须退回接口卡修订，不得在实现侧打补丁或新增临时过渡开关。
  - `mesh/ptyhost/**` 严格按 **`P2-08 → ACC M1 → P3-00a`** 顺序推进。

---

## 1. 身份域、持久化 Schema 与状态机（A 部分）

### 1.1 强类型身份与编码格式（禁止新增语义不明的 `AccountID`）

| 类型（Go / Swift） | 所有者 | 构成与规范编码格式 | 生命周期 |
| --- | --- | --- | --- |
| `LocalHostID` | `LocalHost` | 固定格式 `lh-<uuidv4>`（小写 RFC 4122 UUIDv4）；本机工作、本机直连池、本机存档与布局唯一键 | 永久（随数据根） |
| `ServerIdentity` | 身份库 | `PinnedTrustRoot`：`sha256:<64位小写hex>`（受信协调服务器公钥指纹）；URL 仅定位（规范化 scheme/host 小写/默认端口/尾斜杠/路径），换域名须验同公钥，同 URL 换钥禁止自动复用 | 持久 |
| `MeshPrincipal` | 身份库 | `(ServerIdentity, ImmutableUserID)`；用户改名不影响 `userId`；跨服务器相同 `userId` 永不碰撞 | 持久 |
| `DeviceIdentity` | 身份库 | 按 `MeshPrincipal` 随机生成：`nodeId`（`nd-<32位小写hex>`，128-bit 随机，废弃机器 ID 派生）、Ed25519 密钥对、设备名、`deviceGen`（单调递增）、状态 | 首次登录生成；**仅「移除设备」销毁** |
| `OnlineSessionID` | `MembershipSupervisor` | `os-<32位小写hex>`（128-bit 不可预测随机），在 `Connecting` 阶段生成候选值，经协调服验证绑定后生效，永不复用；客户端自报无授权效力 | **纯内存，永不落盘（PB-2）** |
| `AccessID` | `RemoteAccess` | `ax-<32位小写hex>`（128-bit 随机），绑定宿主本次 `OnlineSessionID` + 经权威快照核验的对端设备及其本次 `OnlineSessionID` + 一个授权来源（**逻辑对端访问**，PB-3） | 纯内存 |
| 宿主会话 ID | `ptyhost.Host` | 复用 `Host.NewSessionID()`（带宿主 epoch 前缀、永不复用，`mesh/ptyhost/host.go:136-140`）+ `shellGeneration`（PB-10）；不新增 `SessionIncarnationID` | 运行期（元数据随存档） |

命名约定：AI 多账号沿用 `AIProfileID` / `AIProfilePoolID`；SSH 用户名沿用 `SSHUsername`。所有其他随机业务 ID 采用显式小写前缀 + UUIDv4/hex（`ar-<uuid>`、`bk-<uuid>`、`sh-<uuid>`、`gr-<uuid>`、`op-<uuid>`、`cred-<uuid>`、`rf-<uuid>`、`dlv-<uuid>`）。

### 1.2 `DeviceIdentity` 状态机、凭据轮换与单一写入者落盘 Schema（PB-2、P0-7）

```text
DeviceIdentity:
  provisioning ──注册确认──▶ registered ──发起移除/收到可信 deviceRemoved──▶ removing ──本地清理提交──▶ removed（不可逆终态）
```

**持久化规则（`MembershipSupervisor` 唯一写入者）**：
- `netd`（直装版）与 `mesh/mobile`（MAS / iOS）均由 Go `MembershipSupervisor` 独占身份选择、凭据修订、上线状态与落盘事务；iOS Keychain 仅作安全存储后端，Swift `AuthStore` 降级为脱敏只读投影，**删除双份凭据写入**。
- 磁盘仅落盘一个原子提交清单文件（`schemaVersion = 1`，写临时文件 + fsync + 原子 rename）；秘密凭据材料按 `credRef` 存于平台 Keychain 或 `0600` 凭据存储，绝不写入清单 JSON：

```json
{
  "schemaVersion": 1,
  "localHostId": "lh-550e8400-e29b-41d4-a716-446655440000",
  "desiredOnline": {
    "principal": {
      "serverFingerprint": "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
      "userId": "usr-01j9k8m7n6p5q4r3s2t1v0w9x8"
    },
    "serverUrl": "https://mesh.example.com",
    "revision": 7
  },
  "identities": [
    {
      "principal": {
        "serverFingerprint": "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        "userId": "usr-01j9k8m7n6p5q4r3s2t1v0w9x8"
      },
      "serverUrl": "https://mesh.example.com",
      "nodeId": "nd-8f91a2b3c4d5e6f708192a3b4c5d6e7f",
      "keyRef": "key-nd-8f91a2b3c4d5e6f708192a3b4c5d6e7f",
      "publicKeyFingerprint": "sha256:fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210",
      "deviceName": "MacBook Pro",
      "deviceGen": 1,
      "state": "registered",
      "credRef": "cred-a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d",
      "credRevision": 4,
      "refreshFamilyId": "rf-11111111-2222-4333-8444-555555555555",
      "createdAt": "2026-12-26T10:00:00Z"
    }
  ],
  "pendingOps": [
    {
      "operationId": "op-99999999-aaaa-4bbb-8ccc-dddddddddddd",
      "kind": "revokeRefresh",
      "principal": {
        "serverFingerprint": "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        "userId": "usr-01j9k8m7n6p5q4r3s2t1v0w9x8"
      },
      "nodeId": "nd-8f91a2b3c4d5e6f708192a3b4c5d6e7f",
      "refreshFamilyId": "rf-00000000-1111-4222-8333-444444444444",
      "credRef": "cred-00000000-1111-4222-8333-444444444444",
      "createdAt": "2026-12-26T09:50:00Z"
    }
  ],
  "obsoleteCredRefs": [
    "cred-00000000-1111-4222-8333-444444444444"
  ]
}
```

- **`pendingOps[].kind` 枚举**：`"register"` | `"remove"` | `"revokeRefresh"`。
- **跨崩溃安全凭据轮换顺序（P0-7）**：
  1. 服务端签发新 refresh/access 凭据（同属 `refreshFamilyId` 或新 login 建立新 `refreshFamilyId`）；客户端将新凭据写入安全存储的新条目 `credRef_new`（不动旧条目）；
  2. 原子提交清单 JSON：将对应 `DeviceIdentity` 的 `credRef` 切为 `credRef_new`、`credRevision++`、更新 `refreshFamilyId`，并将 `credRef_old` 追加至 `obsoleteCredRefs`；
  3. 同步删除安全存储中的 `credRef_old`；成功后下次落盘移除该项 `obsoleteCredRefs`；
  4. **崩溃恢复**：若崩溃发生在步 1→2 之间，清单仍指向 `credRef_old`，启动后可幂等重试轮换（服务端对同一 `refreshFamilyId` 的前代令牌支持幂等轮换或拒绝后重登，保留 `DeviceIdentity`）；若崩溃发生在步 2→3 之间，启动后清扫 `obsoleteCredRefs` 中未被引用的旧凭据。
- **`desiredOnline` 与登出待办原子提交（PB-2、P0-7）**：
  - 登出或换号时，**先封闭旧 `OnlineSession` 远端准入 → 原子落盘提交新 `desiredOnline`（登出为 `null`，换号为目标 `principal`）+ 携带精确 `refreshFamilyId` 与 `credRef` 的 `revokeRefresh` 待办 + 将旧 `credRef` 移出当前身份并入 `obsoleteCredRefs` → 再回收内存资源**。
  - 服务端执行 `revokeRefresh` 仅撤销匹配的 `refreshFamilyId`（绝不按 `principal + nodeId` 误杀后续重新登录产生的新 `refreshFamilyId`）。

### 1.3 `OnlineSession` 纯内存状态机与 A→B→A 边界（PB-2、P0-1）

```text
Offline
  ──Login/AutoConnect──▶ Connecting(attemptOpId, principal, candidateOnlineSessionId)
                             ├─ 持钥认证+注册/恢复+首份绑定 candidateOnlineSessionId 的权威 AuthSnapshot ──▶ Online(onlineSessionId, principal, authRevision, leaseExpiresAt)
                             └─ 失败 / 取消 / 待批准 / 已移除 ──────────────────────────────────────────────▶ Offline(offlineReason)
Online
  ──Logout / Switch / DeviceRemoved / LogoutAll / LeaseExpired / Shutdown──▶ GoingOffline ──封闭+释放──▶ Offline
```

- **消除循环依赖（P0-1）**：`candidateOnlineSessionId` 在 `Connecting` 阶段生成，随设备持钥证明提交给协调服；协调服将其绑定到本次设备登录会话并返回绑定的首份 `AuthSnapshot`；宿主**只有在完整接收并提交首份权威 `AuthSnapshot` 后**才将状态原子切换为 `Online` 并开放 `RemoteAccess`。`Connecting` 期间 `RemoteAccess` 绝对封闭。
- **进程启动永远从 `Offline` 开始**；若磁盘 `desiredOnline != null`，进入全新 `Connecting` 生成全新 `OnlineSessionID`。不持久化 `Connecting` / `GoingOffline`。
- **换代规则**：普通 token 刷新、同次上线内物理链路迁移（Wi-Fi↔5G、Relay↔Direct）**不换代**；登出、换号、移除设备、Logout All、租约过期重连、进程重启**必须换代**。

| A→B→A 重登后必须恢复 | A→B→A 重登后绝不能复活 |
| --- | --- |
| `DeviceIdentity`、设备名、已批准状态 | 旧 QUIC、TLS session cache、旧信令与中继授权 |
| 服务端未撤销未到期的 Share / Grant | 旧 `OnlineSessionID`、旧 `AccessID`、旧授权租约 |
| 仍满足绑定键的自己设备「始终允许」 | 旧「允许一次」与待确认请求 |
| 本机 PTY、直连 SSH、本机审批、本机存档与本机租约 | 旧远端控制租约、旧远端关闭裁定、旧附着 |
| 本机偏好与明确授权的同步来源 | 旧 Mesh 后端、旧 Mesh 拨号与凭据请求、旧 P3-04 审批投递与事件回放 |

### 1.4 协调服三类令牌权限域、认证顺序与设备持钥证明（P0-2、衔接 `43543ff7`）

服务端中间件强制执行**默认拒绝**，所有令牌必须属于下列三类显式权限域之一：

| 令牌权限域 | 签发入口 | 允许访问的唯一路由白名单 | 明确禁止 |
| --- | --- | --- | --- |
| `UnboundAuthSession` | `POST /api/v1/auth/login`（密码 + TOTP，不传 `deviceName`） | `GET /api/v1/hello`、`POST /api/v1/nodes/register`、`POST /api/v1/nodes/{nodeId}/resume`、`POST /api/v1/auth/logout` | 全部账号安全修改、关闭 2FA、节点审批/管理、共享、目录、信令、中继 |
| `PendingApprovalDeviceSession` | `register` / `resume`（设备未获批准时） | `GET /api/v1/nodes/{nodeId}/approval-status`、心跳、`POST /api/v1/auth/logout`、取消待审注册 | 批准自身、改 `RequireNodeApproval`、关 2FA、管理他机、读目录/共享、接入信令数据面 |
| `ApprovedDeviceSession` | `register` / `resume`（设备已批准）或 `approve-by-recovery` | 绑定 `(principal, nodeId, onlineSessionId, refreshFamilyId)` 的全部正常设备与账号操作 | 越权访问他账号或未授权资源 |

**客户端与 `MembershipSupervisor` 认证上线顺序**：
1. 协商协调服版本：`GET /api/v1/hello`（无副作用，返回 `coordinatorProtocolVersion`、`minClientProtocolVersion`、`capabilities`、`serverPublicKeyFingerprint`）；
2. 认证阶段：`POST /api/v1/auth/login`（不传 `deviceName`）→ 取得 `ServerIdentity`、`immutableUserID`（`MeshPrincipal`）与 `UnboundAuthSession`；
3. 身份定位阶段：按 `MeshPrincipal` 查身份库——
   - 已有 `registered` → 生成 `candidateOnlineSessionId`，持 Ed25519 私钥签署持钥证明调 `POST /api/v1/nodes/{nodeId}/resume`；
   - 已有 `provisioning` → 复用该待注册身份与原 `operationId` 重试 `POST /api/v1/nodes/register`；
   - 无可用身份 → 此时获取/确认 `deviceName`，生成随机 `NodeID` + Ed25519 密钥对并原子落盘 `provisioning`，持钥签署调 `POST /api/v1/nodes/register`；
4. **设备持钥证明（`register` 与 `resume` 均必填，P0-2）**：Ed25519 签名覆盖规范载荷 `(serverFingerprint, userId, nodeId, candidateOnlineSessionId, operationId, signedAtUnix)`（±2 分钟窗口 + `operationId` 防重放），服务端验证公钥归属并把本次 `UnboundAuthSession` 升级绑定为 `ApprovedDeviceSession` 或 `PendingApprovalDeviceSession`；
5. 上线门禁：获 `ApprovedDeviceSession` 后建信令并拉取首份绑定 `candidateOnlineSessionId` 的权威 `AuthSnapshot` → 原子进入 `Online` 并开放 `RemoteAccess`。

### 1.5 被移除设备、旧身份退役（D12/PB-6）与最后一台设备丢失恢复（D13、P0-2）

- **被移除设备本地处理**：
  - token 过期 / 401 / 刷新失败 / 临时失联 / `devicePendingApproval` → 关闭 `OnlineSession`（转 `Offline`），**保留 `DeviceIdentity`**；
  - 收到经协调服身份验证的 `deviceRemoved` → 原子提交 `removing → removed`，销毁密钥与凭据，清理本地关联缓存与「始终允许」条目；
  - `ServerIdentity`（服务器公钥）变化 → 隔离旧记录并拒绝自动复用，提示用户显式处理。
- **服务端 `Removed` 终态与旧身份一次性退役（D12/PB-6）**：
  - 彻底删除 `deduplicateOwnerNodesTx`、`deduplicateOwnerNodes`、`replacedApprovedMachine`、machineID 换钥例外与按主机名删历史节点；
  - `removed` 为不可逆终态，服务端保留永久退役记录（`nodeId` + `publicKeyFingerprint`），拒绝旧 ID 或旧密钥重注册；
  - 存量确定性旧身份一次性退役，同步释放用户/License 配额、作废旧授权与凭据、禁止重注册。
- **最后一台已批准设备丢失恢复与审批防绕过（D13、P0-2）**：
  - **开启 `RequireNodeApproval` 前置条件**：必须已开启 2FA（`TOTPEnabled == true`）；未开 2FA 时返回 HTTP `409` + 结构化错误码 `twoFactorRequired`；开启设备审批期间禁止经 `handleAuthTOTPDisable` 直接关闭 2FA（须先由 `ApprovedDeviceSession` 关闭审批，或走恢复/管理员重置）。
  - **独立单事务强认证恢复（避免恢复码双消费，P0-2、P1-1）**：
    - `POST /api/v1/nodes/{nodeId}/approve-by-recovery` 为**独立免前置登录令牌的强认证端点**（不要求先调 `POST /api/v1/auth/login`），请求体携带 `{username, password, recoveryCode, nodeId, publicKey, deviceName, candidateOnlineSessionId, operationId, recoveryDeviceProof}`；
    - **恢复专用持钥证明 `recoveryDeviceProof`**（新设备尚未完成登录、未知 `userId`）：Ed25519 签名覆盖规范载荷 `(serverFingerprint, normalizedLowercaseUsername, nodeId, publicKeyFingerprint, candidateOnlineSessionId, operationId, signedAtUnix)`（±2 分钟窗口 + `operationId` 防重放）；
    - 服务端在**单个数据库事务**中：按 `normalizedLowercaseUsername` 唯一解析账号 `UserModel`（同 `handlers_auth.go:185-199`，多命中或不存在直接失败）→ 校验密码 → 行锁/CAS 原子校验并**一次消费**一枚一次性恢复码（**拒绝普通 6 位 TOTP**，修复 `handlers_auth.go:160` 忽略 DB 写错及并发重用漏洞，写盘失败整个事务回滚）→ 按解析后的 `serverFingerprint` 与 `normalizedLowercaseUsername` 验证 `recoveryDeviceProof` → 将 `nodeId` 唯一绑定到该账号 `userId` 并批准（或按 `operationId` 幂等注册并批准）→ 直接签发 `ApprovedDeviceSession`（含新 `refreshFamilyId`）；
    - 普通密码 + TOTP 登录永不自动批准新设备；无恢复码时仅服务器管理员可重置。
  - **安全设置与 2FA 变更门禁**：修复 `handlers_auth.go:492-553`，`handleAuthTOTPDisable` 与 `handleAuthUpdateSecurity` 必须要求 `ApprovedDeviceSession`（严禁 `UnboundAuthSession` 或 `PendingApprovalDeviceSession` 调用）。

---

## 2. 授权协议、所有权边界与撤权原语（B 部分）

### 2.1 工作所有权四类表与接口分型（P0-02、P0-08）

| 会话类型 | 工作所有者 | 访客撤权 / 下线后的行为 |
| --- | --- | --- |
| 本机已有会话（本机终端 / 直连 SSH / 本机 Agent） | `LocalHost` | 摘除远端附着，本机进程与本机控制权完全不受影响 |
| 自己设备远程创建的本机工作（D7） | `LocalHost`（创建时明确告知） | 断开远端附着，独立本机工作继续运行 |
| 外部共享访客创建的托管 shell（D7） | 对应 `AccessScope`（受限工作所有者） | **立即终止**（不可存活于授权之外） |
| 本机已有会话的单会话共享（D8/D9） | 原工作所有者（归属字段永不改写） | 摘除访客附着，原会话归属与状态完全不变 |

**接口分型**：`ptyhost` 拆为 `LocalWorkController`（仅本机控制面 `connsvc`/`LocalHost` 持有）与 `RemoteSessionOperator`（仅 `RemoteAccess` 为存活 `AccessScope` 构造，内嵌不可扩张能力集与资源约束）。彻底删除 `Caller.Local`、空 `hostUserID` 通配、`authorizeManage = authorizeView`、`connsvc` 两处 `Caller{Local:true}` 默认构造、网络层 `ptyManager.CloseAll()` 与 `terminateDisallowedBackends`。

### 2.2 统一能力表（8 个产品能力组 = 9 个 Wire 能力 ID）、蕴含关系与交集公式（D2/D3/D4、PB-1、P1-1/2）

| 产品能力组 | Wire 能力 ID | 可用档位（自己设备） | 首次账号默认 | 能力蕴含与附加约束 |
| --- | --- | --- | --- | --- |
| 1. 查看状态与监控 | `metrics.live` | `allow \| deny`（不可弹窗） | `deny`（首次 Mac 登录引导开启，D3） | 仅实时直连；云端快照见 §4.2 |
| 2a. 终端（只看） | `terminal.observe` | `allow \| ask \| deny` | `ask` | 含授权范围内的 `list`/`inspect` 与只看输出；支持整机或单会话绑定 |
| 2b. 终端（可操作） | `terminal.operate` | `allow \| ask \| deny` | `ask` | **蕴含同资源范围内的 `terminal.observe`**（含 `list`/`inspect`）；明示完整 OS 权限（D10） |
| 3. 管理会话 | `terminal.manage` | `allow \| ask \| deny` | `ask` | 控制 `create`/`rename`/`terminate`；**不蕴含对既有会话的 `terminal.operate`**；**单会话共享永久禁止（D9）** |
| 4. 文件传输 | `files.sftp` | `allow \| ask \| deny` | `ask` | 独立于 PTY；单会话共享禁止 |
| 5. SSH 到本机 | `host.ssh` | `allow \| ask \| deny` | `deny` | — |
| 6. 端口转发 | `port.forward` | `allow \| ask \| deny` | `ask` | 必带显式 `allowedPorts[]` |
| 7. 访问本机局域网 | `lan.access` | `allow \| ask \| deny` | `deny` | 必带 `allowedCIDRs[]` + `allowedPorts[]`，默认排除宿主自身接口地址（D16） |
| 8. 审批 AI 代理 | `agent.approve` | `allow \| ask \| deny` | `ask` | 阶段 3 P3-04 接入，绑定 `DeliveryID`（§5.4） |

**操作到能力组合映射（P1-2）**：
- 创建新交互式远端 PTY（`PEER_PTY` `attachMode=create`）：需 **`terminal.manage` + `terminal.operate`**；
- 创建无初始交互流的后台托管 PTY（`PEER_PTY_CTRL` `create`）：需 **`terminal.manage`**（后续附着操作仍须 `terminal.operate`）；
- `PEER_PTY_CTRL` `list`/`inspect`：需 **`terminal.observe`**（或被 `terminal.operate` 蕴含），严格按授权范围裁剪；`rename`/`terminate` 需 **`terminal.manage`**。

**偏好归属与删除自签策略（D2、D4、PB-1）**：
- 本机偏好由 `LocalHost` 独占、仅在 Mac 本机修改：① 全局总闸 `remoteAccessEnabled`；② 每账号一张表 `accountPolicies[MeshPrincipal]`；③ 自己设备「始终允许」表（键：`MeshPrincipal + HostDeviceIdentity + PeerNodeID + PeerKeyFingerprint + Capability + NormalizedResourceConstraint`，仅自己已批准设备，D5）。
- **PB-1 与 D15 的职责边界（P0-5）**：删除节点自签策略（`SignNodeSelfPolicy / VerifyNodeSelfPolicy / PolicySignature`）、服务端提权拦截与服务端→节点策略回推合并。服务端保存的宿主能力仅为**无签名只读展示投影**，绝不替宿主批准任何实时远端访问；服务端存储的云端监控快照读取控制则由服务端依据**权威 Share/Grant + 设备批准状态 + 宿主显式 `cloudMetricsUpload` 开关**独立执行（见 §4.2）。

**唯一权限交集与确认裁定规则（先展开能力依赖，再严格按 `DENY > ASK > ALLOW` 裁定，P0-1 / P1-1）**：
```text
第 1 步 · 展开全部能力依赖集合 ExpandedSet：
  - 请求 terminal.operate   → 展开为 {terminal.operate, terminal.observe}（同资源约束）
  - 交互式创建 PEER_PTY     → 展开为 {terminal.manage, terminal.operate, terminal.observe}
  - 其他单项能力            → 展开为其自身（含规范化目标约束）

第 2 步 · 对 ExpandedSet 中每一项 (cap, normalizedConstraint) 按严格优先级裁定（DENY > ASK > ALLOW）：
  1. DENY（最高优先级）：平台不支持 / 全局总闸关闭 / 对端未批准或租约失效 / SubjectGrant 不含该项 / 资源越界 / 本机账号表为 deny
     → 本项 = DENY（例：terminal.observe=deny 且 terminal.operate=allow 时，因展开项 observe 命中 deny，整笔拒绝，绝不绕过只看禁令）
  2. ASK（次高优先级，绝不被本机 allow 短路）：
     • 外部共享开启「每次连接都要我确认（requireConfirmEachTime == true）」，或
     • 本机账号表为 ask 且未命中自己设备「始终允许」表
     → 本项 = ASK（metrics.live 不可为 ask）
  3. ALLOW（最低优先级）：非 DENY 且非 ASK（本机账号表为 allow，或命中自己设备「始终允许」表，且无共享强制确认）
     → 本项 = ALLOW（直接满足，不产生确认弹窗）

第 3 步 · 整笔请求汇总裁定：
  - ExpandedSet 中任一项为 DENY → 整笔请求立即返回 accessDenied（不弹确认框、不部分放行）；
  - 全部项为 ALLOW → 立即签发 AccessID（按 ExpandedSet 逐项建立不可扩张子作用域）；
  - 无 DENY 且至少一项为 ASK → 进入确认队列，弹窗明确列出全部待确认能力与规范化目标约束；
    用户批准时再次在锁内按第 1–2 步复核当前策略（防止排队期间策略收窄），通过后签发 AccessID。
```

### 2.3 全流类型入口矩阵（无默认放行分支，P0-04、P1-2）

| `StreamKind` | 所属阶段 | 所需授权 / 能力 | 说明 |
| --- | --- | --- | --- |
| `PEER_HELLO` | 传输协商 | 已验证对端 TLS 身份 + 权威快照中可识别对端；**无需 `AccessID`** | 仅返协议版本、`instanceId`、最小连接能力；不弹窗、不占配额 |
| `PING_DIAG` | 传输诊断 | 已验证对端 TLS 身份 + `OnlineSession` 存活；**无需 `AccessID`** | 仅最小往返延迟探测（`clientTime` → `serverTime`），零业务元数据（与 `P2-11` 补丁 G 一致） |
| `ACCESS_REQUEST` | 访问申请 | 已验证对端身份 + 权威 `AuthSnapshot` 核验 `peerOnlineSessionId` 与有效租约 | 执行 `RequestAccess / Wait / Cancel`（§2.7） |
| `PEER_PTY` | 业务流 | 有效 `accessId` + `terminal.observe` 或 `terminal.operate`（`create` 另需 `terminal.manage`） | 不可扩张 attachment 权限集；携带 `visibleFromOffset` |
| `PEER_PTY_CTRL` | 业务流 | 有效 `accessId` + 按子操作校验（§2.2 映射表） | 单会话访客禁止枚举或操作他会话；未授权与不存在统一错误语义 |
| `PEER_SFTP` | 业务流 | 有效 `accessId` + `files.sftp` | 彻底解耦 `AllowHostPTY`；单会话共享禁止 |
| `HOST_SSH` | 业务流 | 有效 `accessId` + `host.ssh` | SFTP 卸载若走 `PEER_SFTP` 须另检 `files.sftp` |
| `SUBNET_TCP` | 业务流 | 有效 `accessId` + `lan.access` + DNS 解析后 IP 双重网段校验（排除宿主自身地址） | 复用后端绑定已验证实际 IP/端口 |
| `STREAM_LOCAL_PORT` | 业务流 | 有效 `accessId` + `port.forward` + 端口白名单 | 复用后端绑定原始批准端口 |
| `PEER_METRICS` | 业务流 | 有效 `accessId` + `metrics.live` | 自动轮询禁止弹窗；`deny` 即拒绝 |
| 任意未知 `StreamKind` | — | **默认拒绝**（`invalidRequest` / `upgradeRequired`） | 禁止 `default` 放行 |

### 2.4 单会话共享权威绑定与操作矩阵（D8/D9/D10、PB-9/10、P0-4）

**单会话权威资源绑定（P0-4）**：
- 服务端创建的单会话 `Grant` 永久冻结不可变资源绑定：`SingleSessionResource{hostLocalHostId, hostNodeId, hostSessionId, shellGeneration}`（由宿主创建共享时签发提交，服务端落库不可变）。客户端请求中的 `expectedShellGeneration` 仅为断言检查，**绝不能扩大或改写授权目标**。
- 宿主在共享建立时记录不可变边界对象 `SingleSessionShareBoundary{grantId, hostSessionId, shellGeneration, visibleFromOffset}`，生命周期与该 `(hostSessionId, shellGeneration)` 绑定：
  - 访客重连、快照重拉、同 Grant 下多设备接入均复用同一 `visibleFromOffset`（绝不重新采样）；
  - 初始帧仅取共享开始时刻的可见渲染画面（不含 scrollback 与隐藏备用缓冲）；所有续接强制校验 `resumeOffset >= visibleFromOffset`；
  - 若 `shellGeneration` 发生替换或宿主重启（`hostSessionId` 失效），宿主立即封闭对应 `AccessScope` 并标记该单会话授权永久终态（返回 `sessionTerminated` / `resourceScopeMismatch`），绝不自动跟随新 shell。

| 操作 | 只看（`terminal.observe`） | 可操作（`terminal.operate`） | 宿主本机（`LocalHost`） |
| --- | :---: | :---: | :---: |
| 接收 `visibleFromOffset` 起的输出、尺寸事件与初始可见画面 | ✓ | ✓ | ✓（含全量历史） |
| `list` / `inspect` 本授权对应会话 | ✓ | ✓ | ✓ |
| 输入、粘贴、终端自动应答 | ✗ | 仅获控制权后（共享写模式同样禁止无权者写） | ✓ |
| 调整真实 PTY 尺寸 | ✗ | 仅获控制权后（`ptyhost/size.go` 同步验权限集） | ✓ |
| 请求控制权（`claim_control`） | ✗ | ✓（主人可随时收回，**禁止强制抢占主人**） | ✓ |
| 修改全会话 `writeMode` | ✗ | ✗ | ✓ |
| 结束 / 重命名 / 分屏新建 / 再共享 | ✗ | 单会话 **✗**；整机管理需 `terminal.manage` | ✓ |

### 2.5 远端 PTY 启动参数严格白名单 `RemoteTerminalOptions`（P0-13 / `ACC-01-C`）

- 所有远端创建路径（`PEER_PTY` `attachMode=create` 与 `PEER_PTY_CTRL` `create`）只能经 `RemoteTerminalOptions` 构造 `LaunchSpec`；**删除黑名单 `blockedPTYEnvKeys`**；JSON 解码启用严格模式（**拒绝任意未知字段**）。
- 精确校验规则：
  - `term`：可选，正则 `^[A-Za-z0-9_.+-]{1,64}$`（空则默认 `xterm-256color`）；
  - `colorterm`：枚举 `""` | `"truecolor"` | `"24bit"`；
  - `lang` 与显式列举的 `lc_*`（仅允许 `LC_CTYPE`、`LC_ALL`、`LC_MESSAGES`、`LC_COLLATE`、`LC_TIME`、`LC_NUMERIC`）：必须匹配 `^[A-Za-z]{2,3}(_[A-Za-z]{2})?\.(UTF-8|utf8)$` 或 `^(C|POSIX)\.UTF-8$`（长度 ≤ 32，严禁宽松子串匹配）；
  - 远端 `create` 时的 `command`/`args`/`cwd`：仅当具备 `terminal.manage` 且 `attachMode=create` 时允许传递（`cwd` 规范化绝对路径，无空字节；空 `command` 启动宿主默认登录 shell）；**`attach` / `observe` / `takeover` / `resume` 一律禁止携带 `remoteTerminalOptions`、`command`、`args`、`cwd`、`labels`、`ringCapacityBytes`**，出现即 `invalidRequest`。
- 禁止远端设置任何代理变量（`HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY`/`NO_PROXY` 及大小写变体）、`SSH_AUTH_SOCK`、`AIRTTY_HOOK_*`、`PATH`、加载器变量或任意自定义键。
- 派生 PTY 基础环境在 Unix 与 Windows 两侧同时剥离 `QUIC_GO_DISABLE_RECEIVE_BUFFER_WARNING`；`ProcessEnv`、进程句柄、启动回调仅归 `LocalHost` 本机内部接口（保留本机 Agent 注入 `AIRTTY_HOOK_*`）。

### 2.6 `RemoteAccess` 撤权原语（含局部子作用域收窄）与逻辑访问键（PB-3、PB-4、P0-3）

```go
// ScopeKey 标识 Access 内的一个不可扩张能力与资源切片（解决多能力 Access 局部策略收窄与复合操作竞态，P0-3 / P0-2）
type ScopeKey struct {
    Capability   CapabilityID
    ResourceHash string // 规范化资源/端口/网段约束的稳定摘要
}

type Access interface {
    ID() AccessID
    // Run 在存活的根 Access 与全部必需 requiredScopes 同时未封时执行回调（复合操作如交互式创建传入
    // [terminal.manage, terminal.operate, terminal.observe]）；任一已封立即返回 ErrAccessRevoked。
    Run(ctx context.Context, requiredScopes []ScopeKey, fn func(ctx context.Context, op AccessOp) error) error
    // Narrow 在独占闸下封闭不再满足新策略/新单会话代次的子作用域，锁外关闭挂于其上的资源并等待其 in-flight Run；
    // 无关子作用域保持存活（例如关闭 SFTP 不中断同一 Access 下的 PTY）。
    Narrow(allow func(ScopeKey) bool, reason RevokeReason)
    // Close 在独占闸下封闭根 Access 与全部子作用域 → 取消 ctx → 锁外关闭全部已登记资源 → 等待所有在途 Run 返回；
    // 幂等支持并发重复调用 Close。
    Close(reason RevokeReason)
}

type AccessOp interface {
    // Commit 在共享闸下原子核验根与全部 requiredScopes 均未封后执行不可逆短步骤；禁止在 Commit 内做阻塞网络 I/O。
    Commit(step func() error) error
    // Own 在同一闸锁下核验根与全部 ownerScopes 均未封并将 res 挂到 ownerScopes 上（任一 ownerScope 后续被 Narrow 封闭即关闭 res）；
    // 若任一已封，立即同步关闭 res 并返回 ErrAccessRevoked。
    Own(ownerScopes []ScopeKey, res io.Closer) error
}
```

- **复合操作与资源归属映射（P0-2）**：
  - 交互式新建 PTY（`PEER_PTY` `attachMode=create`）：`requiredScopes = [terminal.manage, terminal.operate, terminal.observe]` 联合提交；
    - 外部访客新建的托管 shell 进程（D7）：`ownerScopes = [terminal.manage]`（撤销 `manage` 或 `Access.Close()` 立即终止进程）；
    - 自己设备新建的独立本机工作（D7）：进程归 `LocalHost` 不挂入 `Access`，仅其远端附着流以 `ownerScopes = [terminal.operate, terminal.observe]` 登记；
    - 所有可操作远端附着流：`ownerScopes = [terminal.operate, terminal.observe]`（任一被收窄即断流，撤销 `manage` 仅阻止新建/管理不误杀已附着操作）；只看附着流：`ownerScopes = [terminal.observe]`。
- **不变量（PB-4 + P0-3 + P0-2）**：`Narrow` 返回后被撤销子作用域**零新副作用、零迟到活后端**；复合操作在提交瞬间若任一依赖作用域已封即整笔拒绝；`Close` 返回后整笔 `Access` **零新副作用、零存活资源**；已交付 OS/网络的字节不追回。
- **逻辑访问键与物理链路迁移（PB-3）**：
  - `AccessID` 绑定**逻辑对端访问**（宿主 `OnlineSessionID` + 经权威 `AuthSnapshot` 核验的对端设备与对端 `OnlineSessionID` + 授权来源），**不绑定物理 QUIC 连接**。Relay↔Direct、Wi-Fi↔5G 替换物理连接时，重新验明双方 `OnlineSessionID`、隐私策略（P0-6）与授权后续接。
  - 可续接后端键：`BackendKey = AccessID + ScopeKey + StreamKind + NormalizedVerifiedTarget + BackendID`。普通查找与并发登记冲突使用同一套全字段匹配（消除 `resumable_manager.go:192-199` 仅比公钥漏洞；同 `BackendID` 不同目标并发登记直接拒绝）。
  - `SUBNET_TCP` 保存 DNS 解析并批准后的真实 IP、端口与网段约束；`STREAM_LOCAL_PORT` 与 `HOST_SSH` 保存原始批准端口。策略收窄通过 `Access.Narrow` 撤销全部不再满足约束的子作用域与已 detach 后端。恢复目标缺失或约束不匹配返回 `resumeUnavailable`，禁止隐式新建替代后端。
  - `ptyhost` 中远端控制租约、远端关闭裁定、远端附着及链路替换键均挂在对应 `AccessScope` 下，`Narrow` 或 `Close` 时整批丢弃。

### 2.7 独立访问请求与 60 秒确认协议完整生命周期（P1-01、P1-3、D5、D6）

```text
对端开启 StreamAccessRequest 流：
  1. 发送 RequestAccess(requestId, peerOnlineSessionId, subject, resource, capabilities[], targets{ports[], cidrs[]})
  2. 宿主在权威 AuthSnapshot 核验对端身份、peerOnlineSessionId、租约与权限交集：
     ├─ 全部 ALLOW → 复用已有同范围活跃 Access 或原子占用配额签发新 AccessID，写回 status="allowed" 并关闭流；
     ├─ 任一 DENY  → 写回 status="denied" + errorCode 并关闭流；
     └─ 存在 ASK：
          ├─ 无可用本机 GUI（锁屏/App未运行）→ 立即写回 status="denied", errorCode="interactionUnavailable"（不等 60s，D6）；
          └─ 按去重键归并到宿主独占 Pending 队列（60s 从首次有效请求起算，重连/重复请求不延长）：
               • 流保持打开并先发一帧非终态响应 status="pending"{requestId, deadline}；
               • 若对端网络抖动断流，可在 deadline 前重开 StreamAccessRequest 发 action="wait"{requestId} 重新订阅结果，或发 action="cancel"{requestId} 取消本次等待；
               • 用户决定后：宿主在锁内复核当前策略未收窄（防排队期间关权限）→ 原子写终态 status="allowed"（签发 AccessID 并占配额）或 status="denied"(accessDenied / confirmationExpired) 并关闭等待流；
               • 宿主下线 / 授权撤销 → 终态 status="denied"(onlineSessionClosed / accessRevoked)，迟到 UI 决定无效。
```

- **确认去重键（P1-3）**：`(peerNodeId, peerOnlineSessionId, authSource, normalizedResource, sortedNormalizedPorts, sortedNormalizedCIDRs, sortedRequestedCaps)`。两个不同端口、网段或会话目标**绝不共用一次确认**；同一用户动作发起的多条相同请求附着到同一个 Pending（不重置 60s 计时、不弹第二个框）；新增能力不得静默并入已确认集合；配额在签发 `AccessID` 时原子占用、在 `Access.Close()` 时原子释放；同一时刻只展示一个确认弹窗（展示权威目录主体名，`displayHintDeviceName` 仅辅助）；自动监控、预热、后台重试**禁止**触发确认弹窗。

### 2.8 整份授权快照 + 120s 租约、多授权目录与服务端事务（PB-5、D1、D11、D16、P0-1/7/10、P1-2/3/4）

1. **整份授权快照 + 120s 租约（PB-5 / D1 / P0-1）**：
   - `AuthSnapshot` 包含 `onlineSessionId`、`authRevision`、`leaseExpiresAt`（120 秒 TTL）、`peers[]`（含 `principal`、`nodeId`、`publicKeyFingerprint`、`approved`、`online`、`onlineSessionId`、`privacyMode`、`privacyRevision`、`routeEndpoints[]`）与 `grants[]`（含不可变 `resource`、`grantExpiresAt`、`maxConcurrentAccess`、`crossAccountRelayOnly`、`requireConfirmEachTime`）。
   - 宿主按 `authRevision` 单调递增原子替换整份快照（拒绝乱序/旧版本）；任何缺口或重连重拉整份；信令续约载荷绑定 `(onlineSessionId, authRevision)`，迟到续约不得延长旧快照。
   - 断联时宿主拒绝全部新访问、已有访问在 `leaseExpiresAt`（≤120s）内全部关闸；撤销区分 UI 两态（「撤销已提交，等待设备确认」vs「设备已确认断开」）；彻底删除长期离线 `GrantTicket` 准入与撤销表裁剪依赖。
2. **多授权目录拆分（P1-4，M2 随权威快照落地）**：
   - `PeerDirectory[MeshPrincipal, NodeID]`（身份、在线、当前 `onlineSessionId`、隐私模式与按查看方裁剪的路由）与 `AccessDirectory[MeshPrincipal, ShareID, GrantID, Resource, Capabilities]` 分离，禁止按节点去重合并；业务请求显式指定 `subject.kind` 与 `grantId`。
3. **四类独立计数口径（P1-02、D11）**：
   - 领取次数（服务端 `Share`）：每个接收方账号首次成功建立 `ShareRecipient` 计 1 次，重复活跃领取幂等返回原记录；并发领取与撤销在同一服务端事务内串行；
   - 同时访问数（宿主 `RemoteAccess`）：每个存活逻辑 `AccessID`（含可续接后端）占 1 名额，同账号多设备各占 1 名额，Hello / `PING_DIAG` / 控制流 / 附着迁移不重复占位；
   - 托管工作数（宿主 `ptyhost`）与技术资源上限（流/ring/连接）独立于产品配额。
4. **`ShareRecipient` 状态机与延期（P0-07、P1-03、P1-4）**：
   - `ShareRecipient(shareId, granteePrincipal)` 四态：`active` | `left`（接收方主动退出，若共享未撤销且有余量可重领）| `revoked`（主人单人撤销封禁，原码不可重领，仅主人可显式 `reinstate` 回 `active`）；整共享撤销为不可逆终态 `shareRevoked`。
   - 产品授权期限 `grantExpiresAt`（来自 `Share.expiresAt`）与 120s 在线租约 `leaseExpiresAt` 严格分离：到期前延长推进 `authRevision`，宿主原地延长活跃访问寿命；已结束工作不复活；撤销终态不可被延期覆盖；到期后须建新共享。
5. **带版本移除设备预检（P1-05、P1-4、P1-2）**：
   - `POST /api/v1/nodes/{nodeId}/removal-plan` 返回 `RemovalPlan{planVersion, nodeId, publicKeyFingerprint, invalidatedShares[], activeRecipientCount, activeAccessCount, affectedActiveSessions[], retainedLocalWorkNote, unknownRealtimeFlag}`。
   - `planVersion` 由完整用户确认影响集合 `(deviceState, sortedInvalidatedShareIds, sortedActiveRecipientIds, sortedKnownActiveAccessIds, sortedAffectedActiveSessionIds, unknownRealtimeFlag)` 的确定性版本构成；任意一项变更（含同一 Access 下新增会话）即推进 `planVersion`。
   - `DELETE /api/v1/nodes/{nodeId}` 提交 `{planVersion, acknowledgeUnknownRealtime}`：版本不匹配返回 `409 impactChanged`；当 `unknownRealtimeFlag == true`（目标离线无法确认实时人数）且 `acknowledgeUnknownRealtime != true` 时返回 `400 invalidRequest`。
6. **Logout All 全通道收口（P0-10）**：
   - `POST /api/v1/auth/logout-all` 在单一数据库事务中推进账号 `TokenVersion`、关闭全部登录会话、撤销所有 `refreshFamilyId` 与 Watch 授权（与 refresh 签发共享序列化边界，并发 refresh 绝不产出新有效凭据）；提交后断开全部信令、WSS Relay、UDP Relay（UDP Relay token 校验绑定有效设备、未退役状态与 `TokenVersion`），终止 APNs 后续投递资格；所有端转 `Offline` 并保留 `DeviceIdentity`。

---

## 3. 版本化 Wire、错误码与规范 JSON 示例（C 部分）

### 3.1 协议主版本、无副作用协商与能力按里程碑生效（D12、PB-6、P1-5）

- 本机控制面：`ControlProtocolVersion = "3.0"`、`ControlMinProtocolVersion = "3.0"`（当前 `2.0`）。
- 对端流协议：`PeerControlProtocolVersion = "2.0"`（当前 `1.0`）。
- 协调服务端：`GET /api/v1/hello`（无副作用，返回 `coordinatorProtocolVersion: "2.0"`、`minClientProtocolVersion: "2.0"`、`capabilities[]`、`serverPublicKeyFingerprint`），客户端在每个协调服请求携带 `AirTTY-Coordinator-Protocol: 2.0`。
- **能力生效与主版本提升时机（P1-5，拒绝空宣称）**：
  - M0（`ACC-00-F/G`）仅新增类型与 golden，**不修改 `control_protocol.go` 现行 `2.0`/`1.0` 常量**；
  - `M1-I` 装配时提升 `ControlProtocolVersion="3.0"` / `PeerControlProtocolVersion="2.0"`，仅登记 M1 实际落地的能力：本机控制面 `acc.remoteAccess`、`acc.accessConfirmation`，对端流 `peer.accessRequest`、`peer.accessScopedPTY`、`peer.splitCapabilities`；
  - 后续里程碑按实际落地补登记至必需集合：`M2` 补 `acc.membership`、`M2-R` 补 `peer.relayWake`、`M3` 补 `acc.connectionScope`（M1–M3 仅作内部集成，不对外发布；M5 前全量收齐，零降级分支）；
  - **解耦控制面与对端能力列表**：`ControlCapabilities()` 不再盲目继承仅对端使用的 ACC 能力（如 `peer.relayWake`），`PeerControlCapabilities()` 不暴露仅本机控制面使用的能力（如 `acc.accessConfirmation`），既有 P2 共享 PTY 能力保留不变。
- **全方向不兼容验收矩阵**：

| 方向 | 期望行为 | `upgrade.target` 与展示方 |
| --- | --- | --- |
| 旧 App → 新 netd | 中间件拒绝，零副作用 | `app`（新 netd 返回 412） |
| 新 App → 旧 netd | `GET /v1/conn/hello` 版本不符，零副作用 | `localNetd`（App 复用 `NetdNotice.restartPending(featuresLimited: true)`） |
| 旧对端 → 新 Mac | `PEER_HELLO` 或 `StreamOpenRequest` 拒绝，绝不降级旧 PTY 布尔 | `peerNetd`（双方报升级） |
| 新对端 → 旧 Mac | `PEER_HELLO` 返回 1.0，在开任何业务流前失败，零副作用 | `peerNetd`（新对端向用户提示「请更新对方 Mac」） |
| 新客户端 → 旧协调服 | `GET /api/v1/hello` 404 或版本过旧，本机工作照常，远端在注册/登录副作用前失败 | `server`（客户端向用户提示「请更新协调服务器」） |
| 旧客户端 → 新协调服 | 缺 `AirTTY-Coordinator-Protocol: 2.0` 或版本过旧，在任何认证/注册/授权副作用前 412 拒绝 | `app`（新协调服返回 412；客户端按过旧提示升级） |

### 3.2 新增本机控制面与协调服务端路由

- **本机控制面（仅本机 socket / cbridge）**：`GET /v1/acc/membership`、`POST /v1/acc/login`、`POST /v1/acc/logout`、`POST /v1/acc/switch`、`GET/PUT /v1/acc/policies/global`、`GET/PUT /v1/acc/policies/account`、`GET/DELETE /v1/acc/always-allow`、`GET /v1/acc/confirmations`、`POST /v1/acc/confirmations/{requestId}`、`GET /v1/acc/active-access`、`POST /v1/acc/active-access/{accessId}/disconnect`、`GET /v1/acc/audit-log`、`PUT /v1/acc/privacy-mode`、`GET /v1/acc/events`（携带 `onlineSessionId` 投影域）。
- **协调服务端**：`GET /api/v1/hello`、`POST /api/v1/auth/login`、`POST /api/v1/auth/logout`、`POST /api/v1/auth/logout-all`、`POST /api/v1/nodes/register`、`POST /api/v1/nodes/{nodeId}/resume`、`POST /api/v1/nodes/{nodeId}/removal-plan`、`DELETE /api/v1/nodes/{nodeId}`、`POST /api/v1/nodes/{nodeId}/approve-by-recovery`、`GET /api/v1/acc/auth-snapshot`、`PUT /api/v1/nodes/{nodeId}/privacy-mode`。

### 3.3 对端 2.0 `StreamOpenRequest` 字段契约与模式矩阵（P1-7）

对照现行 `mesh/proto/stream_open.go:5-30`：
- **彻底删除字段**：`grantTicket`（由 `accessId` + 权威 `AuthSnapshot` 取代）、自由 `env` map（由严格白名单 `remoteTerminalOptions` 取代）。
- **字段规则矩阵（`PEER_PTY` 四种 `attachMode` 与非 PTY 续接）**：

| 模式 | 必填字段 | 允许可选字段 | 严禁出现（出现即 `invalidRequest`） |
| --- | --- | --- | --- |
| `PEER_PTY` · `create` | `controlProtocol("2.0")`, `kind`, `accessId`, `hostOnlineSessionId`, `attachMode("create")`, `clientInstanceId`, `cols`, `rows` | `remoteTerminalOptions`, `command`, `args`, `cwd`, `labels`, `ringCapacityBytes`, `resumable`, `displayHintDeviceName` | **`sessionId`**（必须由宿主签发，PB-10）、`resumeOffset`、`resumeBackendId`、`controlLease`、`ackedShellGeneration`、`expectedShellGeneration` |
| `PEER_PTY` · `attach` / `takeover` | `controlProtocol`, `kind`, `accessId`, `hostOnlineSessionId`, `attachMode`, `clientInstanceId`, `sessionId` | `cols`, `rows`, `resumable`, `resumeOffset`, `resumeBackendId`, `controlLease`, `ackedShellGeneration`, `expectedShellGeneration`, `displayHintDeviceName` | `remoteTerminalOptions`、`command`、`args`、`cwd`、`labels`、`ringCapacityBytes` |
| `PEER_PTY` · `observe` | `controlProtocol`, `kind`, `accessId`, `hostOnlineSessionId`, `attachMode("observe")`, `clientInstanceId`, `sessionId` | `resumable`, `resumeOffset`, `resumeBackendId`, `expectedShellGeneration`, `displayHintDeviceName` | `remoteTerminalOptions`、`command`、`args`、`cwd`、`labels`、`ringCapacityBytes`、`cols`、`rows`、`controlLease`、`ackedShellGeneration` |
| `PEER_SFTP` / `HOST_SSH` / `SUBNET_TCP` / `STREAM_LOCAL_PORT` / `PEER_METRICS` | `controlProtocol`, `kind`, `accessId`, `hostOnlineSessionId`（另加 `target` for `SUBNET_TCP`、`remotePort` for `STREAM_LOCAL_PORT`） | `resumable`, `resumeBackendId`, `resumeOffset`, `displayHintDeviceName` | 全部 PTY 字段（`attachMode`/`cols`/`rows`/`sessionId`/`remoteTerminalOptions`/`command`/`args`/`cwd`/`controlLease`） |

### 3.4 规范 JSON 示例（合法单值，`ACC-00-F` golden 基准）

**1) `ACCESS_REQUEST` 请求与两类响应（非终态 `pending` vs 终态 `allowed`）**：
```json
{
  "action": "request",
  "requestId": "ar-550e8400-e29b-41d4-a716-446655440001",
  "peerOnlineSessionId": "os-9a2f00112233445566778899aabbccdd",
  "subject": {
    "kind": "shareGrant",
    "grantId": "gr-550e8400-e29b-41d4-a716-446655440099"
  },
  "resource": {
    "kind": "terminalSession",
    "sessionId": "mpty-ep7-4b1c001122334455",
    "expectedShellGeneration": 3
  },
  "capabilities": ["terminal.observe"],
  "targets": {
    "ports": [],
    "cidrs": []
  },
  "displayHintDeviceName": "iPhone 17 Pro"
}
```
```json
{
  "status": "pending",
  "requestId": "ar-550e8400-e29b-41d4-a716-446655440001",
  "deadline": "2026-12-26T10:01:00Z"
}
```
```json
{
  "status": "allowed",
  "requestId": "ar-550e8400-e29b-41d4-a716-446655440001",
  "accessId": "ax-3e8a00112233445566778899aabbccdd",
  "hostOnlineSessionId": "os-3e8a00112233445566778899aabbccdd",
  "grantedCapabilities": ["terminal.observe"],
  "visibleFromOffset": 18432,
  "grantExpiresAt": "2026-12-27T10:00:00Z",
  "leaseExpiresAt": "2026-12-26T10:02:00Z"
}
```

**2) 业务开流 `StreamOpenRequest`（对端 2.0，`observe` 示例，不含任何启动字段）**：
```json
{
  "kind": "PEER_PTY",
  "controlProtocol": "2.0",
  "accessId": "ax-3e8a00112233445566778899aabbccdd",
  "hostOnlineSessionId": "os-3e8a00112233445566778899aabbccdd",
  "attachMode": "observe",
  "clientInstanceId": "ci-550e8400-e29b-41d4-a716-446655440010",
  "sessionId": "mpty-ep7-4b1c001122334455",
  "expectedShellGeneration": 3,
  "resumable": true,
  "resumeOffset": 18432
}
```

**3) 权威 `AuthSnapshot`（与上文 `ACCESS_REQUEST` 组成完整合法授权链：跨账号访客 `routeEndpoints: []` 遵守 D17，另附同账号自己设备条目对照）**：
```json
{
  "onlineSessionId": "os-3e8a00112233445566778899aabbccdd",
  "authRevision": 42,
  "leaseExpiresAt": "2026-12-26T10:02:00Z",
  "peers": [
    {
      "principal": {
        "serverFingerprint": "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        "userId": "usr-01j9guest00000000000000000000"
      },
      "nodeId": "nd-11223344556677889900aabbccddeeff",
      "publicKeyFingerprint": "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "approved": true,
      "online": true,
      "onlineSessionId": "os-9a2f00112233445566778899aabbccdd",
      "privacyMode": "standard",
      "privacyRevision": 3,
      "routeEndpoints": []
    },
    {
      "principal": {
        "serverFingerprint": "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        "userId": "usr-01j9k8m7n6p5q4r3s2t1v0w9x8"
      },
      "nodeId": "nd-22334455667788990011aabbccddeeff",
      "publicKeyFingerprint": "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
      "approved": true,
      "online": true,
      "onlineSessionId": "os-7b4c00112233445566778899aabbccdd",
      "privacyMode": "standard",
      "privacyRevision": 2,
      "routeEndpoints": ["192.168.1.24:41820"]
    }
  ],
  "grants": [
    {
      "shareId": "sh-550e8400-e29b-41d4-a716-446655440077",
      "grantId": "gr-550e8400-e29b-41d4-a716-446655440099",
      "granteePrincipal": {
        "serverFingerprint": "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        "userId": "usr-01j9guest00000000000000000000"
      },
      "resource": {
        "kind": "terminalSession",
        "hostLocalHostId": "lh-550e8400-e29b-41d4-a716-446655440000",
        "hostNodeId": "nd-8f91a2b3c4d5e6f708192a3b4c5d6e7f",
        "hostSessionId": "mpty-ep7-4b1c001122334455",
        "shellGeneration": 3
      },
      "capabilities": ["terminal.observe"],
      "maxConcurrentAccess": 1,
      "requireConfirmEachTime": false,
      "crossAccountRelayOnly": true,
      "grantExpiresAt": "2026-12-27T10:00:00Z"
    }
  ]
}
```

### 3.5 冻结 19 项 ACC 错误码与全通道映射（18 项新增 + 1 项已有 `upgradeRequired`，P1-6）

- **非终态区分**：确认等待为 `ACCESS_REQUEST` 非终态响应 `status: "pending"`（本地控制面查询返回 HTTP `202` 载荷，不属于失败错误码）。
- **结构化错误封装**：本机控制面沿用 `conn.APIError{code, message, retryable, stage, upgrade?, reason?}`；对端流沿用 `proto.StreamOpenResponse{ok:false, errorCode, error, upgrade?}`；协调服务端统一输出 `{"code":"<camelCase>","reason":"<optional>","message":"...","upgrade":{...}}`（彻底替代 `isTOTPChallengeError` 字符串子串兜底）。
- **Go `mesh/conn/wire.go` 强制约束**：`ErrorCode.Valid()` 与 `ErrorCode.Retryable()` 采用显式穷举 switch（**禁止默认返回 `true`**），19 项中仅 `authorizationUnavailable` 为有界可重试，其余 18 项一律 `Retryable() == false`；未知错误码解码直接报错。产品「同时访问数」配额统一使用 `accessLimitReached`（原 `maxSessions` 仅保留作技术底层流上限）。

| # | 错误码（camelCase） | 状态 | HTTP | 可重试 | 通道（Local / Peer / Coord） | 语义与客户端约束 |
| :---: | --- | --- | :---: | :---: | --- | --- |
| 1 | `offline` | 新增 | 503 | 否 | Local / Peer | 宿主处于 `Offline`，不自动重试 |
| 2 | `onlineSessionClosed` | 新增 | 409 | 否 | Local / Peer / Coord | 所属 `OnlineSessionID` 已关闭，须重建上下文 |
| 3 | `authorizationUnavailable` | 新增 | 503 | **是（有界）** | Local / Peer / Coord | 协调服暂不可达或无法拉取权威快照 |
| 4 | `authorizationStale` | 新增 | 409 | 否 | Local / Peer | 租约过期或 `authRevision` 落后，须重同步后重新申请 |
| 5 | `devicePendingApproval` | 新增 | 403 | 否 | Local / Coord | 设备待批准，落账号状态投影，**禁止触发 TOTP 弹窗** |
| 6 | `deviceRemoved` | 新增 | 403 | 否 | Local / Coord | 设备已永久退役，本地提交不可恢复擦除 |
| 7 | `accessDenied` | 新增 | 403 | 否 | Local / Peer | 策略禁止或用户明确拒绝，**禁止自动重试或二次弹窗** |
| 8 | `accessRevoked` | 新增 | 403 | 否 | Local / Peer | 访问或子作用域已撤销，立即释放资源，禁重建工作 |
| 9 | `grantExpired` | 新增 | 403 | 否 | Peer / Coord | Share/Grant `grantExpiresAt` 已过，不重试 |
| 10 | `resourceScopeMismatch` | 新增 | 403 | 否 | Peer | 目标超出单会话/端口/网段约束（与不存在统一外部错误语义防枚举） |
| 11 | `confirmationExpired` | 新增 | 408 | 否 | Local / Peer | 60s 无人确认自动拒绝，**禁止自动重拨** |
| 12 | `interactionUnavailable` | 新增 | 503 | 否 | Local / Peer | 锁屏 / App 未运行 / 无可用确认界面，立即失败（D6） |
| 13 | `accessLimitReached` | 新增 | 429 | 否 | Peer | 达到「同时访问数」产品配额上限 |
| 14 | `resumeUnavailable` | 新增 | 410 | 否 | Peer | 可续接后端缺失、已撤或目标不匹配，**禁隐式新建** |
| 15 | `impactChanged` | 新增 | 409 | 否 | Local / Coord | 移除预检 `planVersion` 已过期，刷新预检后重确认 |
| 16 | `privacyModeConflict` | 新增 | 409 | 否 | Local / Peer / Coord | `relayOnly` 或跨账号默认中继与直连请求冲突，禁降级直连 |
| 17 | `totpRequired` | 新增 | 401 | 否 | Local / Coord | 登录需要 6 位动态码或恢复码（唯一触发 TOTP 弹窗依据） |
| 18 | `twoFactorRequired` | 新增 | 409 | 否 | Local / Coord | 开启新设备审批等高敏操作前必须先开启 2FA（D13） |
| 19 | `upgradeRequired` | **已有** | 412 | 否 | Local / Peer / Coord | 单主版本闸，`upgrade.target` 取 `app \| localNetd \| peerNetd \| server` |

---

## 4. 隐私模式、监控三分与 `EgressPurpose` 接口（D 部分）

### 4.1 `PrivacyMode`、写入栅栏与跨账号默认仅中继（D14、D17、P0-6、PB-8）

- 枚举：`PrivacyMode = "standard"` | `"relayOnly"`。
- **全通道 `privacyRevision` 写栅栏（P0-6）**：
  - 统一 wire 字段名为 `privacyRevision`（单调递增 `uint64`）；节点注册、心跳、信令更新、模式切换与 `AuthSnapshot.peers[]` 全部携带 `privacyRevision`。
  - 切往 `relayOnly` 的精确顺序：① 宿主先本地置 `privacyMode=relayOnly`、`privacyRevision++`，**立即停发所有候选地址与 LAN `SMLD` 信标、禁止直连拨号与直连缓存复用，并同步封闭且关闭全部正在承载业务的存量直连 QUIC 连接与直连流**（存活逻辑 `AccessID` 仅允许在重新核验后经合规 UDP/WSS 中继续接，PB-3）；② 向服务端提交 `PUT /api/v1/nodes/{nodeId}/privacy-mode {privacyMode:"relayOnly", privacyRevision}`；③ 服务端在事务中校验 `privacyRevision > current` 后显式清空已保存的 `Endpoints`、`LANSubnets` 与受限主机元数据，并发布替换投影；若服务端提交失败，宿主保持本地 fail-closed（存量直连维持关闭且绝不恢复直连）直至重试成功或下线。
  - 服务端对任意心跳/信令/注册中的候选写入，**凡 `privacyRevision < current` 或当前节点为 `relayOnly` 一律丢弃拒绝**（彻底封死切换前在途心跳迟到写回旧候选的漏洞）。
- **跨账号默认仅中继与禁直连复用（D17、P0-6）**：
  - 跨账号共享对端，以及任一方处于 `relayOnly` 时，**数据面与控制面双重强制禁直连**：① 服务端按查看方白名单构造投影（不发 `Endpoints`/`LANSubnets`/`Hostname`/`OSType`/`NATType`/`HostSSHUser`），抑制 `punch_request` / `punch_start`；② 宿主拨号器与入站连接准入同时禁止建立或复用任何既有缓存直连 QUIC 连接，强制只走合规 UDP/WSS 中继。
- **独立 `relay_wake` 信令**：无地址 `relay_wake{targetNodeId, onlineSessionId}` 唤醒中继，彻底解耦打洞信令与中继唤醒。
- **本机控制面（PB-8）**：遵循同 OS 用户非信任边界裁定（`BACKLOG.md:106`），不给 `c.sock` 加令牌；服务端从源头按查看方（`ownerStandard` / `ownerRelayOnly` / `crossAccountShare`）白名单投影，确保跨账号或 Relay-Only 下对端 `netd` 根本收不到敏感候选与指纹。

### 4.2 监控数据流三分与服务端快照 ACL（D3、D15、P0-5）

1. **实时直连查看（`metrics.live`）**：走宿主 `RemoteAccess`（默认 `deny`，首次 Mac 登录引导一键开启；服务端展示投影不参与授权）。
2. **上传监控快照与云端告警（`cloudMetricsUpload`）**：独立本机开关，**默认 `false`**，由宿主显式同步该开关状态给服务端；未开启时 `daemon.go:3234-3249` 零上报。
3. **服务端存储快照读取 ACL（P0-5）**：服务端读取快照接口必须验证**权威 Share/Grant（含监控能力）或同账号已批准设备 + 宿主 `cloudMetricsUpload == true`**；宿主关闭 `cloudMetricsUpload` 或撤销 Share/Grant 时，服务端**立即停止外部读取并清理/失效存量外部可读快照**；「允许一次」绝不打开持续上报。

### 4.3 `EgressPurpose` 接口、网络发现默认与 `HARD-P0-5` 边界（D14、PB-7、P1-8）

```go
type EgressPurpose string

const (
    EgressDirectSSH    EgressPurpose = "directSSH"
    EgressMeshPeer     EgressPurpose = "meshPeer"
    EgressCoordination EgressPurpose = "coordination"
    EgressRelayUDP     EgressPurpose = "relayUDP"
    EgressRelayWSS     EgressPurpose = "relayWSS"
    EgressSTUN         EgressPurpose = "stun"
    EgressDNS          EgressPurpose = "dns"
)

type EgressMode string

const (
    EgressBypassStrict     EgressMode = "bypassStrict"     // 物理口绑定失败或无授权 DNS 时 fail-closed 返回 routeUnavailable
    EgressBypassBestEffort EgressMode = "bypassBestEffort" // 尽量绕过 TUN，允许按配置回退 OS
    EgressDirectOS         EgressMode = "directOS"         // 走宿主默认路由（含 TUN）
)

type DialEgressDecision struct {
    Mode                   EgressMode
    AllowPublicDNSFallback bool // 默认 false，须显式开启与披露
    AllowPublicSTUN        bool // 默认 false，须显式开启与披露
    AllowCoordinatorSTUN   bool // 默认 true（协调服自带双端口 STUN，stun.go UDP 3478/3479，无第三方）
    CanonicalHostKey       string // EgressDirectSSH 为 serverRecordId（无记录时为规范化 host:port）；全局 Mesh 用途为空串
}

type EgressPolicy interface {
    ResolveDialPolicy(purpose EgressPurpose, canonicalHostKey string) DialEgressDecision
}
```

- **所有者与禁止双写**：`HARD-P0-5` 独占 `EgressPolicy` 实现与 `BypassTUN` 偏好解析；ACC 仅通过 `EgressPolicy` 只读消费，**禁止两边各自实现 `refreshMeshBypass()`**。`EgressBypassStrict` 失败时严格返回 `routeUnavailable`（不静默回退 TUN）；`Relay-Only` 冲突返回 `privacyModeConflict`。
- **端口映射与 STUN 默认（PB-7 / D14）**：Go（`mesh/netd/state.go:318-319`）与 Swift（`MeshDaemonModels.swift`，含缺字段解码与旧偏好迁移）默认 `EnablePortMap = false`、`EnablePublicSTUN = false`；删除 `portmapper.go:634-648` 永久 UPnP 回退；Close 等待在途探测并清理迟到成功映射；`HARD-P0-5` 列为 **ACC 发布阻断门**（不阻塞 M1 开工）。

### 4.4 隐私边界诚实披露（产品文案冻结）

1. Relay-Only / 跨账号共享下，对端看不到本机 LAN/WAN 候选地址与未授权主机指纹；
2. 中继与协调服务器仍可见连接来源 IP；
3. 持久设备身份意味着同账号内设备可关联；
4. 授予已有交互 shell `terminal.operate` 等同于提供该 OS 用户权限，不承诺 OS 用户内文件隔离；
5. 已送达对端或已执行的命令无法追溯擦除；把主机登录账号即信任该主机持有账号令牌。

---

## 5. P2-09、存档、UI 衔接与 P3-04 原语（E 部分）

### 5.1 `ConnectionScope` 与可比较键设计（P1-8、`P2-09` 附录）

```go
type ConnectionScopeKind string
const (
    ScopeLocal ConnectionScopeKind = "local"
    ScopeMesh  ConnectionScopeKind = "mesh"
)

// ConnScopeKey 为纯值类型、可直接作为 ConnKey 前缀参与 map 比较
type ConnScopeKey struct {
    Kind              ConnectionScopeKind
    LocalHostID       LocalHostID
    ServerFingerprint string          // 仅 ScopeMesh 非空
    UserID            string          // 仅 ScopeMesh 非空
    OnlineSessionID   OnlineSessionID // 仅 ScopeMesh 非空
}

// BoundConnectionScope 随 RoutePlan / Ticket / BusinessOwner 携带，绑定不可替换的网络依赖句柄
type BoundConnectionScope struct {
    Key        ConnScopeKey
    Dependency MeshNetworkDependency // 仅 ScopeMesh 非空，由规划时从当前 OnlineSession 捕获，后续绝不重查「当前」
}
```

- 凡完整路径任一跳依赖 Mesh（`HOST_SSH`、`SUBNET_TCP`、Mesh 跳板再 SSH、原生 Mesh 流）均归属 `ScopeMesh`；直连 SSH 与纯 SSH 跳板归 `ScopeLocal`，登出/换号不断；`trust_name.go` 别名扩展至 `ServerIdentity + TargetDeviceIdentity`；保留 P2-09 全部安全保障与 P0-2 回归门。

### 5.2 Swift 目录、存档、Mesh 历史与布局迁移（P1-06、P1-9、D16）

- 本机目录键与本机存档键由账号键改为稳定 `LocalHostID`；远端节点投影独立绑定 `(MeshPrincipal, OnlineSessionID)`，旧上线投影随下线整体丢弃。
- **Mesh 历史来源隔离与访客不存档（D16、P1-9）**：
  - 本机工作存档归 `LocalHostID`，离线/换号连续；
  - 经 Mesh 访问自己远端设备且明确允许持久化的终端历史，按完整来源 `(MeshPrincipal, RemoteNodeID, RemoteSessionID)` 隔离存储，**跨账号不可见、绝不自动同步上传给其他账号**；
  - 外部共享访客附着（`subject.kind == shareGrant`）默认 `doNotPersist(guestOfShare)`，禁止落盘终端存档；
  - 同步片段保留 `SnippetMeshSyncService` / `MobileSnippetAccountJournal` 的来源隔离与显式导入保障。
- **必须原样保留**：`TerminalCheckpointAuthority`、保存序号、真实文件版本、删除 fence、终态保存结算、真实 PTY、`shellGeneration`、`staleWrite` 防护；目录操作列表直接消费宿主返回的有效资源能力；删除 `SnapshotSync.swift:46-68` 按设备名隐藏旧本机节点的推断。

### 5.3 与 `43543ff7`（`NETD-notice-visibility`）正交衔接

- `NetdNotice`（`App/macOS/Mesh/NetdNotice.swift`）保持只承载本机 daemon 进程健康，本机 3.0 升级复用 `.appUpdateRequired` / `.restartPending(featuresLimited:)`；
- `OnlineSession` 状态、待批准、已移除与凭据过期走独立账号状态投影；有人连着走菜单栏常驻指示 + RemoteAccess 面板；60s 确认走独立单模态队列；
- 移除设备影响确认复用 `NetdRestartConfirmationTarget` 的「打开弹窗不可变捕获 + 提交原子核验 `impactChanged`」模式；
- 删除 `MeshDaemonController+Authentication.swift:211-225` `isTOTPChallengeError` 字符串兜底与 `:146` 非 TOTP 错误弹窗滞留，统一按 `totpRequired` 结构化错误码分流，保留 `isDaemonTransportFailure` 与 `totpChallengeGeneration`；M4 删 `logout()` 中的 `onWillLogoutAccount` 本机封存。

### 5.4 P3-04 双向生命周期审批投递原语（P0-16、P1-9）

M0 冻结以下最小原语，完整手机审批流留给 `P3-00` / `P3-04`：
- `ApprovalDelivery` 绑定双方上线生命周期：`{deliveryId, brokerHostId, brokerOnlineSessionId, approvalId, attemptId, actionDigest, recipientDeviceId, recipientOnlineSessionId, allowedDecisionScope, expiresAt}`；
- `CloseDelivery(deliveryId)` / `CloseBrokerSessionDeliveries(brokerOnlineSessionId)` / `CloseRecipientDeliveries(recipientDeviceId, recipientOnlineSessionId)`：
  - **宿主（Broker）下线** → 立即关闭其下全部远程投递（本机 `Pending` 保留），服务端同步撤销待处理项、待发命令、重投与推送任务；
  - **接收端设备下线、被移除或 `agent.approve` 授权被撤销** → 服务端与宿主同步关闭对应 `Delivery`，来自该失效接收端上线或已撤授权的迟到决定一律拒绝；
- Broker 在同一提交边界验证 `Delivery` 仍存活且双方上线绑定与 `actionDigest` 一致后才 `Resolve`；**同意一次绝不升级为工作区级授权**；A→B→A 必须新建 `Delivery`。

---

## 6. 完整无冲突子卡文件边界与确定性验收矩阵

### 6.1 全量独占文件表（自包含，可直接核验互不重叠）

| 波次 / 子卡 | 独占文件或目录 | 交接顺序与完成约束 |
| --- | --- | --- |
| **波次 0 · `HARD-P0-1a`** | `mesh/netd/portmapper.go`、`mesh/netd/portmapper_status.go`、`mesh/netd/portmapper*_test.go`、`mesh/netd/state.go`（默认值 + 旧偏好一次性迁移）、`mesh/netd/net_prefs_test.go`、`Packages/SSHMonKit/Sources/SSHMonCore/Mesh/MeshDaemonModels.swift` | 零 ACC 依赖，立即可派；删永久 UPnP 回退、Close 等在途并删迟到映射、Go/Swift 默认关（注：`daemon.go:2631` 与 `magicsock.go:1529` 现已消费 `prefs.EnablePublicSTUN`，本卡不碰该二文件，留给 M1-I / `HARD-P0-5` / M2 串行接手） |
| **波次 0 · `HARD-P1-1`** | `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalAppearanceStore.swift`、`TerminalSessionEventHandler.swift`、SwiftTerm 远端查询应答文件 | 零 ACC 依赖，立即可派；远端 OSC 52 默认不放行，查询应答收口 |
| **M0 · `ACC-00-A/B`** | `docs/refactor/PLAN.md`、`docs/refactor/TASKS.md`、`docs/refactor/cards/P2-00-interface.md` | 避开并行 `P2-08e`，在其收尾后合入 |
| **M0 · `ACC-00-C/D/E`** | `docs/refactor/design/mesh-membership.md`、`isolation-privacy-audit-20261225.md` §5、`cards/P2-09-pull-contract.md`、`cards/P2-11-interface.md`、`cards/ACC-00-interface.md` | 本批交付，过 Codex `APPROVE_FOR_M0` 冻结 |
| **M0 · `ACC-00-F`** | `mesh/proto/`（新 ACC wire 文件 + `stream_open.go` 新增 ACC 字段/错误码）、`mesh/conn/wire.go`（追加 18 项新 `ErrorCode` + 穷举 `Valid()`/`Retryable()`）、新 `mesh/conn/testdata/contract/acc/**` | 依赖 E 冻结；**不改 `mesh/proto/control_protocol.go` 现行 `2.0`/`1.0` 常量**，不破坏既有编译 |
| **M0 · `ACC-00-G`** | 新 `Packages/SSHMonKit/Sources/SSHMonCore/RemoteAccess/Contract/**` 及测试 | 与 F 并行，只读 F 的 golden，含 19 项错误码与 `totpRequired` 结构化分流类型 |
| **M0 · `ACC-00-H`** | 新 `docs/refactor/design/remote-access/**`、App 对应原型目录 | 与 F/G 并行；apple-design 五维 Critical/High=0 + 用户审批 |
| **M0 · `HARD-P0-5`** | `mesh/conn/bypass/**`、`mesh/connsvc/preferences.go`、`mesh/netd/conn_preferences.go`、`mesh/netd/magicsock.go`（`EgressPolicy` 接线） | 实现 `EgressPurpose`/`DialEgressDecision`；与 M2 串行交接 `conn_preferences.go` / `magicsock.go`，列为 ACC 发布阻断门 |
| **M1 · `ACC-01-A`** | 新 `mesh/remoteaccess/**` | `RemoteAccess`、PB-4 `Access.Run(Commit/Own)/Narrow/Close`、内存态 `MembershipSupervisor` 骨架、60s 确认队列、同时访问数配额 |
| **M1 · `ACC-01-B`** | `mesh/ptyhost/**`（排除 `ACC-01-C` 下列文件） | `LocalWorkController`/`RemoteSessionOperator` 分型、PB-9 `visibleFromOffset`、PB-10 宿主签发 ID、删 `Caller.Local`/空 `hostUserID`/`authorizeManage=authorizeView` |
| **M1 · `ACC-01-C`** | `mesh/ptyhost/env.go`、`launch.go`、`process_unix.go`、`process_windows.go`、`mesh/netd/cmd/sshmon-netd/main.go` | `RemoteTerminalOptions` 白名单、剥离 `QUIC_GO_DISABLE_RECEIVE_BUFFER_WARNING` |
| **M1 · `ACC-01-D`** | `mesh/netd/inbound_streams.go`、`inbound_stream_auth.go`、`inbound_stream_wire.go`、`inbound_peer_registry.go`、`inbound_grants.go`、`inbound_device_removal.go`、`pty_inbound.go` | `PEER_HELLO`/`PING_DIAG`/`ACCESS_REQUEST` 入口分派、删流级产品配额、`terminateDisallowedBackends` 与网络层 `CloseAll` |
| **M1 · `ACC-01-E`** | `mesh/netd/sftp.go`、`host_ssh.go`、`local_forwards_inbound.go`、`inbound_tcp_bridge.go`、`resumable_manager.go`、`resumable_session.go` | `BackendKey` 全字段匹配、子作用域 `Own` 登记、策略收窄按目标撤销含 detach 后端 |
| **M1 · `ACC-01-F`** | `mesh/connsvc/http_pty_sessions.go`、`stream_pty_hosted.go`、`service.go`、`mesh/netd/connsvc_local_pty.go`、`agent_local_pty_control.go`、`agent_broker_control.go` | 迁本机调用方至 `LocalWorkController`，删两处 `Caller{Local:true}`，Broker/Hook/ResumeScheduler 前移至 `LocalHost` |
| **M1 · `ACC-01-G`** | `mesh/connsvc/peer_control.go`、`stream_pty_peer.go`、`mesh/netd/peer_stream_open.go`、`resumable_leg.go` | 对端 `ACCESS_REQUEST` 协议客户端、删单一 Grant 自动选取与拒绝自动重试 |
| **M1 · `ACC-01-H`** | 新 `Packages/SSHMonKit/Sources/SSHMonCore/RemoteAccess/**`、新 `App/macOS/RemoteAccess/**` 及测试 | 最小可用 Mac 60s 确认闭环与结构化错误消费（依赖 H 原型审批） |
| **M1 · `ACC-01-I`** | `mesh/proto/control_protocol.go`（升 3.0/2.0 与分离控制/对端能力列表）、`mesh/proto/models.go`（删自签策略字段）、`mesh/netd/daemon.go`、`daemon_startup.go`、`state_tx.go`、`connsvc_hooks.go`、`conn_runtime.go`、`mesh/conn/planner.go`、App 生命周期装配文件 | 最后装配、提升主版本常量、删除节点自签策略与旧调用链、跑跨模块集成测试与旧符号归零检查 |

### 6.2 确定性验收矩阵（26 项全量反例与双轨门禁）

| # | 验收场景 | 必须通过的确定性证明与反例 |
| :---: | --- | --- |
| 1 | A→B→A 切号重登 | 同 `DeviceIdentity`、新 `OnlineSessionID`；旧上线 ID 自报、同设备旧授权重放、旧远端租约、旧附着、旧「允许一次」、旧可续接后端、旧 P3-04 投递全拒 |
| 2 | 本机离线工作（P0-1b） | 零 Mesh listener、零 LAN `SMLD` 信标、零 STUN、零路由器端口映射；本机 PTY / 直连 SSH / 本机审批完整可用 |
| 3 | PortMapper 终态（P0-1a） | 永久 UPnP 回退已删；Close 等待在途探测并清理迟到成功映射；Go/Swift 默认、缺字段解码与旧偏好迁移均为关 |
| 4 | 能力策略收窄与展开（P0-1/P0-3） | `observe=deny` 且 `operate=allow` 时因展开依赖直接整笔 `DENY`；共享强制确认不被本机 `allow` 短路；多能力 Access 下关闭 SFTP / 端口 / 网段仅终止受影响子作用域与后端（含已 detach），同 Access 下 PTY 与本机工作零中断 |
| 5 | 撤权竞态与复合提交屏障（PB-4/P0-2） | 冻结交互式创建（`[manage, operate, observe]` 联合提交）、PTY 输入/尺寸/控制/关闭与 SFTP/TCP 拨号/登记/恢复后调 `Narrow`/`Close`：任一依赖作用域被撤即整笔拒提交、迟到 `Own` 立即关闭、同 `BackendID` 不同目标并发登记被拒、并发重复 `Close` 幂等、解除屏障后零新副作用 |
| 6 | 物理连接迁移（PB-3） | 同次上线内 Relay↔Direct 或 Wi-Fi↔5G 替换物理连接，重验权威 `AuthSnapshot` 双方 `OnlineSessionID` 与隐私模式后同 `AccessID` 续接；旧上线 ID 续接被拒 |
| 7 | 单会话只看与历史下限（P0-4/PB-9/10） | 初始帧仅含可见画面不含 scrollback 与隐藏缓冲区；重连与快照替换后 `visibleFromOffset` 不变；输入/尺寸/控制/管理/跨会话枚举全拒；`shellGeneration` 替换后旧 Grant 请求新 shell 被拒 |
| 8 | 单会话可操作 | 主人优先，访客可请求控制、主人随时收回、禁抢占；禁结束/改名/分屏新建/再共享；界面明示完整 OS 权限 |
| 9 | 远端环境白名单（P0-3） | `PEER_PTY` 与 `PTYCtrlCreateSession` 双入口拒绝代理/`SSH_AUTH_SOCK`/`AIRTTY_HOOK_*`/未知字段/非法 locale；`attach`/`observe`/`resume` 携带启动参数直接 `invalidRequest`；派生环境无 `QUIC_GO_DISABLE_RECEIVE_BUFFER_WARNING` |
| 10 | 多份共享同设备（P1-04） | `AccessDirectory` 不覆盖不混用，并发领取与撤销串行一致，撤销一份不影响另一份有效授权 |
| 11 | 单人撤销、主动退出与延期（P0-07/P1-03） | 主人撤销后原码不可重领（仅主人可 `reinstate`）；接收方 `left` 主动退出与主人撤销语义分离；配额原子占用与释放；到期前延长活跃访问连续，到期或撤销后不复活 |
| 12 | 协调服断联与 120s 租约（D1/PB-5） | LAN 可达但断联时拒新访问、拒断联期间新增能力与新后端准入，既有访问 ≤120s 关闸；乱序快照与迟到旧续约不延长新 `authRevision`；冷启动断联不开放远端 |
| 13 | 跨账号默认中继 & Relay-Only（D14/D17/P0-6/P0-3） | 跨账号零打洞、零 IP/指纹下发、禁止缓存直连复用；切 `relayOnly` 时**立即关闭存量直连 QUIC 与直连流**（提交失败亦保持封闭），仅允许经中继续接；旧 `privacyRevision` 迟到候选写回被拒、服务端旧候选已清空、`relay_wake` 可唤醒、禁直连降级 |
| 14 | 监控三分与快照 ACL（D3/D15/P0-5） | 默认 `metrics.live=deny`、`cloudMetricsUpload=false` 零上报；「允许一次」不开持续上报；关上传或撤权后服务端快照读取立即被拒 |
| 15 | 60s 确认协议（P1-01/P1-3/D5/D6） | 同目标多流合并、不同端口/网段不共用确认；排队期间策略收窄为 `deny` 后批准无效；超时/拒绝不重试；无界面立即 `interactionUnavailable`；迟到决定无效；自动监控不弹窗 |
| 16 | 设备移除与预检（P0-09/P1-05/P1-2） | `affectedActiveSessions`（含同一 Access 下新增会话）或任一影响集合变更均推进 `planVersion` 并报 `impactChanged`；目标离线时 `unknownRealtimeFlag=true` 须显式 `acknowledgeUnknownRealtime`；移除后服务端永久退役、旧 ID/密钥禁重注、离线机下次在线擦除 |
| 17 | 三类令牌域 & D13 恢复码安全（P0-2/P1-1） | `UnboundAuthSession` 与 `PendingApprovalDeviceSession` 越权访问账号安全/关 2FA/审批/目录全拒；`resume` 缺持钥证明被拒；未知 `userId` 的全新设备凭 `normalizedLowercaseUsername` 签署 `recoveryDeviceProof`，经独立 `approve-by-recovery` 单事务原子消费最后一枚恢复码（并发重用与写错回滚均测）；普通密码+TOTP 绝不自动批准 |
| 18 | Logout All 并发（P0-10） | 与 refresh 并发不产生新有效凭据；信令、WSS/UDP Relay、Watch、APNs 后续投递全关；本地转 `Offline` 保留 `DeviceIdentity` |
| 19 | `desiredOnline` 与凭据轮换崩溃注入（PB-2/P0-7） | 登出/换号提交后崩溃重启绝不重选旧账号；凭据轮换在步 1→2、步 2→3 崩溃均可恢复；旧 `revokeRefresh` 按 `refreshFamilyId` 定位绝不误杀重登新登录；迟到 refresh 丢弃；旧确定性 ID 一次性退役清配额 |
| 20 | `43543ff7` 认证分流与顺序 | `devicePendingApproval`/`twoFactorRequired`/安全提示绝不误弹 TOTP 弹窗（仅 `totpRequired` 触发）；登录遵循 `hello → login → Principal → DeviceIdentity → register/resume(持钥)`；daemon 传输故障不清除 OTP 输入 |
| 21 | 连接作用域与 P2-09/P0-2 回归（M3） | 直连 SSH / 纯跳板换号连续且仍单次认证；Mesh 跳板全链随下线关闭；入站 guest 零取材零借池；真实 `ssh -G` / ControlMaster 回归通过 |
| 22 | 存档、目录、Mesh 历史与尺寸回归（M4/P1-9） | 本机存档无账号键，切号不清空标签；跨账号 Mesh 历史完全隔离；访客默认不存档；`staleWrite`、终态保存、控制租约、`shellGeneration`、`outputSize` 全通过 |
| 23 | P3-04 双向投递原语（P1-9） | 宿主下线或接收端下线/被移除/撤权后迟到手机决定均被 Broker 拒绝，本机 `Pending` 保留；同意一次不升工作区授权 |
| 24 | 全方向协议主版本与能力闸（D12/PB-6） | 旧 App / 旧 netd / 旧对端 / 新对端→旧 Mac / 新客户端→旧协调服 / 旧客户端→新协调服，以及同主版本缺失必需能力，均在副作用前报 `upgradeRequired` |
| 25 | 物理 IP 发布阻断门（`HARD-P0-5`） | 可观察网络证据证明非预期第三方零物理 IP 泄露、strict 失败不回退 TUN、无 OS 网络配置变更（`no_os_mutation_test.go`） |
| 26 | 全量双轨门禁与 Golden 链（P1-3） | Go `-race`、跨语言 golden（含可构成合法端到端授权链的快照/请求/开流样例）、金丝雀材料扫描、真实 SSH/OpenSSH、iOS cbridge、`./scripts/test-all.sh` direct + mas 无标记 **PASS** |
