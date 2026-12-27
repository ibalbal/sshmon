# ACC-00-F · ACC Go Wire 类型、错误码与 Golden 契约交付报告

- **卡片**：`ACC-00-F`（依据已冻结契约 `docs/refactor/cards/ACC-00-interface.md` §1.1, §1.2, §1.5, §2.2, §2.5, §2.7, §2.8, §3.1–§3.5, §4.1, §4.3, §5.1, §5.4, §6.1, §6.2 #26）
- **基线提交**：`c6db4e22`
- **状态**：已完成 M0 Go Wire 实现、R1–R3 审查发现的全部结构性修复及本卡范围验证，待 `@verifier` + Codex 6.3 R4 复审签发

## 做了什么

按职责拆分新增 Go 契约文件（全部非测试文件 ≤ 424 行、测试文件 ≤ 476 行，零 `+Part2` 拆分，无补丁或降级开关），严格保持 `mesh/proto/control_protocol.go`（`2.0`/`1.0`）、`mesh/proto/models.go` 与全部既有调用方零破坏：

1. **强类型身份与 URL 规范化（`mesh/proto/acc_identity.go`，424 行）**：
   - `LocalHostID`（`lh-<lowercase RFC 4122 UUIDv4>`）、`SHA256Fingerprint`（`sha256:<64位小写hex>`）、`NodeID`（`nd-<32位小写hex>`）、`OnlineSessionID`（`os-<32位小写hex>`）、`AccessID`（`ax-<32位小写hex>`）及 8 类业务前缀 ID：`RequestID`（`ar-`）、`BackendID`（`bk-`）、`ShareID`（`sh-`）、`GrantID`（`gr-`）、`OperationID`（`op-`）、`CredRef`（`cred-`）、`RefreshFamilyID`（`rf-`）、`DeliveryID`（`dlv-`），均实现 `Valid()` 与严格 JSON `UnmarshalJSON`。
   - `Ed25519PublicKeySHA256`、`ValidImmutableUserID`、`NormalizeUsername`、`NormalizeServerURL`（直接提取原始未解码路径按字面 `/` 分段独立清洗点段并单次解码再规范化 percent-encoding，避免 `%252F`/`%25b` 双重解码且保持 `%2F`/`%3F`/`%23`/`%20` 与原始 Unicode 混排时的分段边界和幂等性，拒绝 NUL、编码点段 `%2e%2e`、userinfo/query/fragment/非法端口）、`ServerIdentity`（含 `SameTrustRoot`）与可比较 `MeshPrincipal`。
2. **单一写入者持久化清单与设备状态机（`mesh/proto/acc_membership.go`，334 行）**：
   - `MembershipStoreSchemaVersion = 1`、`DeviceIdentityState`、`PendingOpKind`、`AuthSessionScope`。
   - `MembershipStoreSnapshot`、`DesiredOnline`（登出显式序列化 `null`）、`DeviceIdentityRecord`、`MembershipPendingOp`：强制 `revokeRefresh` 同时携带有效 `refreshFamilyId` 与 `credRef`；在整体清单校验中落实同 `MeshPrincipal` 至多一条活跃身份、`removed` 禁留凭据引用、`revokeRefresh` 与活跃身份 `credRef`/`refreshFamilyId` 互斥、`revokeRefresh.credRef` 必须登记于 `obsoleteCredRefs`，并拒绝多条 `revokeRefresh` 待办对同一 `credRef` 或 `refreshFamilyId` 声明冲突关联。
3. **持钥证明、带版本移除预检与协调服协商（`mesh/proto/acc_proofs_removal.go`，384 行）**：
   - `DevicePossessionProof`（§1.4）与 `RecoveryDeviceProof`（§1.5，对 `normalizedLowercaseUsername` 签名），含 Ed25519 签验与 ±2 分钟时间窗口校验。
   - `RemovalPlan`、`RemovalPlanVersionInput`、`ComputeRemovalPlanVersion`（覆盖含 `sortedAffectedActiveSessionIds` 在内的完整排序去重影响集）与 `RemovalConfirmRequest` / `ValidateRemovalConfirm`。
   - `CoordinatorHello`（`GET /api/v1/hello`）。
4. **统一 ACC 错误码通道表、方向升级校验与协调服错误封装（`mesh/proto/acc_errors.go`，205 行）**：
   - `ACCErrorChannel`（`Local`/`Peer`/`Coord`）与 `ACCErrorSpecs()` 冻结 19 项 ACC 错误码的 `Code`/`HTTPStatus`/`Retryable`/`Channels` 映射（§3.5）。
   - `UpgradeTarget`（`app|localNetd|peerNetd|server`）、`ValidateUpgradePayload` 与通道方向校验 `ValidateUpgradePayloadForTarget`（协调服 412 仅允许 `target == "app"`，Peer 拒绝 `upgradeRequired` 仅允许 `target == "peerNetd"`，符合 §3.1 矩阵）。
   - 强类型 `CoordinatorErrorCode`（仅允许 §3.5 Coord 通道 10 项 ACC 码 + 既有通用协调服错误 `invalidRequest`/`authRequired`/`authFailed`/`internal`，拒绝 Peer 专属码与未知码）与严格 JSON 解码的 `CoordinatorErrorResponse`。
5. **9 项 Wire 能力、隐私模式与访问请求协议（`mesh/proto/acc_capabilities.go` 235 行，`mesh/proto/acc_access_request.go` 350 行）**：
   - 9 项 `CapabilityID`（`metrics.live` 禁 `ask`、单会话仅允许 `observe`/`operate`、`ExpandCapabilities` 实现 `operate` 蕴含 `observe` 而 `manage` 不蕴含 `operate`）、`PrivacyMode`、`PrivacyModeUpdateRequest`、`RelayWakeSignal`、`ShareRecipientState`、`AccessScopeKey`。
   - `AccessRequest`（`request|wait|cancel`）与 `AccessResponse`（非终态 `pending` vs 终态 `allowed|denied`，显式支持 `visibleFromOffset: 0`，`denied` + `upgradeRequired` 强制携带 `target == "peerNetd"` 升级载荷）。
6. **权威授权快照与 P3-04 双向审批投递原语（`mesh/proto/acc_snapshot.go` 404 行，`mesh/proto/acc_approval_delivery.go` 96 行）**：
   - `AuthSnapshot`、`AuthSnapshotPeer`（严格 JSON 必含 `privacyRevision >= 1`、必填且非 `null` 的数组 `routeEndpoints`（允许空数组 `[]`）、显式 `approved`/`online`）、`AuthSnapshotGrant`（严格 JSON 必含非零 `grantExpiresAt`、显式布尔与配额字段）、`GrantResource`。
   - `AuthSnapshotViewer` + `AuthSnapshot.ValidateForViewer(viewer)`：依据可信查看方 `MeshPrincipal` 与 `PrivacyMode` 推导并强制 D17 跨账号仅中继（拒绝跨账号授权伪造 `crossAccountRelayOnly: false` 或泄漏 `routeEndpoints`）与查看方 `relayOnly` 零直连端点不变量。
   - `ApprovalDelivery`（严格 JSON 解码、绑定双方 `OnlineSessionID`、`AllowsDecisionScope` 防止 `once` 升级为 `workspace`）与 `ApprovalDeliveryCloser`。
7. **远端终端白名单、ACC 2.0 严格开流解码、出站与连接作用域（`mesh/proto/acc_terminal.go` 223 行，`mesh/proto/acc_stream_open.go` 408 行，`mesh/proto/acc_egress_scope.go` 184 行）**：
   - `RemoteTerminalOptions`：严格 `UnmarshalJSON` 拒绝未知/重复键、`null` 值及显式空 locale（`{"lang":""}`/`{"lc_*":""}`），仅 `term`/`colorterm` 允许空串，精确校验 `term`/`colorterm`/`UTF-8` locale 正则。
   - `DecodeACCStreamOpenRequest` + `ValidateACCStreamOpenRequest`：保留 M0 现行 `StreamOpenRequest` 解码兼容，新增 ACC 2.0 专用严格原始 JSON 解码入口，按流类型与模式执行必填/允许字段白名单、存在性检查及可选字段显式出现校验（拒绝零值/空值/`null` 禁止字段，以及 `attach` 显式 `"cols":0,"rows":0`、`observe` 显式 `"resumable":false,"resumeOffset":0`、`create` 显式 `"cwd":""`/`"command":""`/`"args":[]`/`"ringCapacityBytes":0` 等零值绕过），未知 `StreamKind` 均 fail-closed 拒绝。
   - `EgressPurpose`、`EgressMode`、`DialEgressDecision`、`EgressPolicy` 与可比较值类型 `ConnScopeKey`（`local|mesh`）。
8. **流开流头与冻结错误码（`mesh/proto/stream_open.go` 125 行，`mesh/conn/wire.go` 294 行）**：
   - `mesh/proto/stream_open.go` 新增 `StreamAccessRequest`、ACC 字段及 13 项 Peer ACC `StreamOpenErrorCode`（共 18 项，含 `Valid()`/`UnmarshalJSON()`），保留全部既有字段。
   - `mesh/conn/wire.go` 追加 18 项新 ACC `ErrorCode`（共 40 项），`Valid()` 与 `Retryable()` 均为显式穷举 `switch`：19 项 ACC 错误码中仅 `authorizationUnavailable` 可重试，其余 18 项及所有未知码一律 `Retryable() == false`。
9. **Golden 契约夹具与测试（27 份 JSON + 4 个测试文件）**：
   - `mesh/conn/testdata/contract/acc/*.json`（27 份）：覆盖 §1.2 清单、§3.4 端到端自洽跨账号授权链、通道与方向对齐的错误封装（Local `conn.APIError`、Peer `stream-open.access-limit-reached.response.json`、Coord `coordinator-error.upgrade-required.json`（`target: "app"`）与 `coordinator-error.two-factor-required.json`）、带 `channels` 的 19 项 `error-codes.matrix.json`、真实 Ed25519 签名 `recovery-device-proof.json` 与确定性 `removal-plan.json`。
   - `mesh/proto/acc_identity_test.go`（476 行）、`mesh/proto/acc_access_test.go`（417 行）、`mesh/proto/acc_terminal_egress_test.go`（413 行）、`mesh/conn/acc_contract_test.go`（355 行）。

## 删了什么

- 未删除现行 M0 运行路径依赖的既有导出符号（`GrantTicket`、`Env`、`SignNodeSelfPolicy` 与主版本 `2.0`/`1.0` 常量按 `ACC-00-interface.md §3.1, §6.1` 留待 `ACC-01-I` 统一迁移删除）。
- `mesh/conn/wire.go`：移除 `ErrorCode.Retryable()` 对未知错误码默认返回 `true` 的 fallthrough 分支，改为显式穷举 + `default: return false`。
- `mesh/conn/testdata/contract/acc/error.accessLimitReached.json`：删除首轮将 Peer 专属错误码错放为 Local `conn.APIError` 的夹具，替换为 Peer 通道夹具 `stream-open.access-limit-reached.response.json`。

## 验证命令与输出摘要（本卡 M0 Go Wire 范围）

1. **标准检查分步门禁（`./scripts/test-all.sh --only standards`，于干净提交 `4855a075` 上执行）**：
   - 汇总路径：`.build/test-all/20261226-201131-32493/summary.txt`
   - 结论：`PARTIAL`（退出码 `0`，源码一致性：`一致`；所选 4 项标准检查全部 PASS，其余 10 项构建/测试步骤未选）：
     - `apple-standards`: PASS (`0m11s`)
     - `data-isolation`: PASS (`0m02s`)
     - `unwired-hooks`: PASS (`0m00s`，151 scanned, 139 wired, 12 allowlisted)
     - `go-file-size`: PASS (`0m00s`，406 non-test files scanned, 69 legacy exceptions；本卡所有新建与改动文件均 ≤ 476 行、非测试文件 ≤ 424 行)
2. **格式化、静态检查与 Go 竞态/回归测试（在提交 `4855a075` 源码上执行）**：
   - `cd mesh && gofmt -l proto/ conn/`：空输出（0 未格式化文件）。
   - `cd mesh && go vet ./...`：exit 0，零告警。
   - `cd mesh && go test -race -count=1 ./proto/... ./conn/...`：PASS（`sshmon/mesh/proto 1.397s`、`sshmon/mesh/conn 3.052s`、`sshmon/mesh/conn/bypass 12.141s`、`sshmon/mesh/conn/sockopt 2.035s`）。
   - `cd mesh && go test ./connsvc/... ./netd/... ./server/...`：PASS（`connsvc 27.191s`、`connsvc/openssh (cached)`、`netd 53.657s`、`netd/cmd/sshmon-netd 12.466s`、`server 5.229s`）。

## 证据路径

- 标准检查汇总：`.build/test-all/20261226-201131-32493/summary.txt`（结论 `PARTIAL`，仅覆盖 `standards` 组）
- 27 份规范 Golden 夹具：`mesh/conn/testdata/contract/acc/*.json`
- Go 契约与跨账号授权链测试：`mesh/conn/acc_contract_test.go`
- Go 协议层单元与反例测试：`mesh/proto/acc_identity_test.go`、`mesh/proto/acc_access_test.go`、`mesh/proto/acc_terminal_egress_test.go`

## 未完成项与下游联合验收边界

- **本卡当前待闭环**：待 `@verifier` 与 Codex 6.3 对 R4 增量提交复审签发 `APPROVE`。
- **尚未在本卡执行、归下游子卡与阶段联合验收的 `ACC-00-interface.md §6.2 #26` 验收项**（待对应卡片与合并后统一收口）：
  - Swift 跨语言消费并校验 `mesh/conn/testdata/contract/acc/*.json`：归 `ACC-00-G`；
  - 主版本提升 `3.0`/`2.0`、删除 `GrantTicket`/`Env`/`SignNodeSelfPolicy` 及运行时接入：归 `ACC-01-A..I` 与 M2–M5；
  - 完整无标记双轨 `./scripts/test-all.sh`（`--track direct` 与 `--track mas` 均为 `PASS`）、金丝雀材料扫描、真实 SSH/OpenSSH 端到端与 iOS cbridge 联合验收：待合并及 M1–M5 装配门禁执行。
