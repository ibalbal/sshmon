# HARD-P0-5 · EgressPolicy by `EgressPurpose`、直连 SSH 与 Mesh 绕过解耦及 Strict Fail-Closed 交付记录

- **卡片**：`HARD-P0-5`（ACC 发布阻断门，对应 [`ACC-00-interface.md §4.3 / §6.2 #25`](ACC-00-interface.md)、[`isolation-privacy-audit-20261225.md`](../design/isolation-privacy-audit-20261225.md) 缺口 2 & §5 P0-5）
- **基线提交（`<BASE>`）**：`178936c0`（堆叠于 Wave-1 `ACC-00-F` + `HARD-P0-1a`）
- **范围与契约裁定**：
  - 初始独占范围：协调者任务书 `#78`；
  - 协调者 `#84` 批准：`mesh/netd/net_prefs_test.go`（仅更新两处 HARD-P0-5 前旧断言，保留 Wave-1 `HARD-P0-1a` 全部用例）、`mesh/mobile/runtime_lifecycle_test.go:28`、`mesh/netd/magicsock_regions.go`、`mesh/netd/magicsock_oob.go`、`scripts/go-file-size-allowlist.txt`（仅向下收紧）；
  - 协调者 `#90` 批准（R2 架构裁定）：
    1. 扩展文件范围：`mesh/netd/{daemon,daemon_startup,magicsock_startup,conn_runtime}.go`、`mesh/connsvc/business.go`、`mesh/sshcore/{pool_flight,pool_retire}.go`；
    2. **`privacyModeConflict` 阶段边界（`#90 §2`）**：本卡在 Go 传输/连接层定义 `conn.ErrPrivacyModeConflict` 并由 `netd` `errDirectDisabled` 包装（`conn.ToAPIError` 映射为 `ErrCodePrivacyModeConflict`, `retryable: false`, `stage: route`）；不修改 `mesh/netd/control.go`（完整 Relay-Only 控制接口与隐私模式控制路由归属 `ACC M2-R`）；
    3. 批准 `conn.Preferences` 三个 `omitempty` 扩展字段（`meshBypassTUN`、`strictEgress`、`allowPublicDNSFallback`）及 `PUT /v1/conn/preferences` 旧客户端省略字段保留语义；
  - 协调者 `#92` 批准：`mesh/conn/target.go`（`RoutePlan` 非导出 `json:"-"` 不可变 `egress` 决策字段）与 `mesh/connsvc/http_env_prefs.go`（`*bool` 存在性解码）；
  - 协调者 `#110` 批准（R3 冻结终点线裁定）：批准扩展 `mesh/connsvc/{http_internal,openssh_runtime,stream_pty_ssh_open}.go` 并冻结亚毫秒调度抢占威胁模型边界（见第 4 节）；
  - 协调者 `#124` 批准（R4 最终结构裁定与测试边界）：批准 `mesh/sshcore/pool_lease.go`（同步 `newOwnerLocked` 不可变 `egress` 参数）并明确统一 `ConnKey` 身份不变量、OpenSSH 漂移票据 fail-closed 拒绝、UDP 统一解绑（含 Strict `!supportsBind` 与 `tripBypassGuardImpl`）、Strict 拒绝 DNS 返回的 loopback IP、删除测试专用生产标志及单元测试边界。

---

## 1. 做了什么（R1–R5 结构化实现与闭环修复）

### 1.1 `mesh/conn/bypass/**`（冻结 §4.3 `EgressPolicy`、Strict DNS 与精确 Loopback 边界）
- [`mesh/conn/bypass/egress_policy.go`](../../../mesh/conn/bypass/egress_policy.go)（259L）：
  - 直接类型别名复用 `mesh/proto` 冻结的 `EgressPurpose`（7 枚举）、`EgressMode`（3 枚举）、`DialEgressDecision` 与 `EgressPolicy`，零转换胶水。
  - 实现 `PolicyResolver`、`PolicySnapshot`、`CanonicalDirectSSHHostKey`、`ApplyDirectSSHOverride`、`RouteUnavailableError` / `ErrRouteUnavailable`。
  - `egressModeForPolicy` 与 `ApplyDirectSSHOverride` 在 `BypassTUNSupported == false`（如 iOS）时保留 `EgressBypassStrict` 意图（仅 best-effort 降级为 `EgressDirectOS`），确保不支持绕过的平台对全局、单主机、单次覆盖与 Mesh 严格请求均返回 `ErrRouteUnavailable`。
- [`mesh/conn/bypass/egress_dns.go`](../../../mesh/conn/bypass/egress_dns.go)（313L）与 [`mesh/conn/bypass/egress_dial.go`](../../../mesh/conn/bypass/egress_dial.go)（427L）：
  - **Strict Loopback 边界（R3 P0 #1 + R4 P0 #3）**：`strictLoopbackLiteral` 仅豁免字面量 loopback IP（`127.0.0.0/8`、`::1`）或精确 `"localhost"`（直接映射为字面量 `127.0.0.1`/`::1`，绝不交给未绑定系统解析器）。新增 `filterRealIPsForMode` 与拨号/UDP 解析双层守卫：Strict 下任何非 loopback 域名经 DNS 返回的 `127.0.0.0/8` 或 `::1` 一律过滤并拒绝，fail-closed 返回 `ErrRouteUnavailable`，零无绑定 TCP/UDP 拨号。
  - **Strict DNS 统一执行路径**：`EgressBypassStrict` 完全跳过 `systemLookupNetIP`，经 `lookupViaPhysicalDNSServerWithRuntime` 仅向物理口绑定的本地非 Fake-IP DNS 解析（`getLocalNonFakeDNSServers` 过滤 loopback/Fake-IP/link-local）；公共 DNS 兜底（`223.5.5.5` / `119.29.29.29` / `1.1.1.1` / `8.8.8.8`）仅在 `decision.AllowPublicDNSFallback == true` 时启用（默认 `false`）。DNS 缓存键按 `(strict|best, local|public)` 隔离。
  - **严格物理路由证明**：`resolveStrictPhysicalInterface` / `ResolveStrictPhysicalInterfaceLive` 与 best-effort 路由豁免分离；非 loopback 目标即便命中窄虚拟路由（`10.0.0.0/8 -> utun2`、`100.64.0.0/10 -> utun6`）也必须证明并显式绑定物理 NIC，否则 fail-closed 返回 `ErrRouteUnavailable`。`StrictMeshUDPBindCheck` 在严格模式下要求物理默认出口与可绑定物理 NIC。
- 平台单 socket 绑定文件 [`egress_bind_darwin.go`](../../../mesh/conn/bypass/egress_bind_darwin.go)（80L）、[`egress_bind_windows.go`](../../../mesh/conn/bypass/egress_bind_windows.go)（67L）、[`egress_bind_other.go`](../../../mesh/conn/bypass/egress_bind_other.go)（21L）：仅单 socket `IP_BOUND_IF`/`IPV6_BOUND_IF` 与 `IP_UNICAST_IF`/`IPV6_UNICAST_IF`，零 OS 网络配置修改。

### 1.2 `mesh/conn/**` 与 `mesh/sshcore/**`（不可变 `ConnKey` 身份不变量与单一策略决策）
- [`mesh/conn/wire.go`](../../../mesh/conn/wire.go)（306L）：仅在 `Preferences` 新增向后兼容 `omitempty` 字段 `MeshBypassTUN`、`StrictEgress`、`AllowPublicDNSFallback`（默认全 `false`），`mesh/conn` 与 `mesh/connsvc` 全部既有契约 golden 零破坏。
- [`mesh/conn/interfaces.go`](../../../mesh/conn/interfaces.go)（305L）：`ErrRouteUnavailable = bypass.ErrRouteUnavailable`；新增类型化 `ErrPrivacyModeConflict`（`APIError{Code: ErrCodePrivacyModeConflict, Retryable: false, Stage: StageRoute}`）。
- [`mesh/conn/target.go`](../../../mesh/conn/target.go)（125L）、[`mesh/conn/planner.go`](../../../mesh/conn/planner.go)（392L）、[`mesh/conn/request_builder.go`](../../../mesh/conn/request_builder.go)（136L）、[`mesh/conn/dialer.go`](../../../mesh/conn/dialer.go)（294L）：
  - `RoutePlanner` 区分 Mesh（`EgressMeshPeer`）与 DirectSSH（`EgressDirectSSH`），在 `ProxyCommand` 判定前完成策略决策：Strict 下拒绝启动 `ProxyCommand`（Planner 与 `DialHop` 双重防线）并拒绝 `Caps.BypassTUN == false` 的严格请求，均返回 `ErrRouteUnavailable`；Mesh `HOST_SSH` / `SUBNET_TCP` 绝不继承 DirectSSH 绕过偏好。
  - 删除 `BuildConnectionRequest` 中由 `step.BypassTUN` 合成 `EgressMode` 的残留兼容分支；未经过 Planner 写入 `RoutePlan.egress` 的计划保持 `EgressMode == ""`，交由 `NetDialer` 查询唯一注入的 `EgressPolicy`。
- [`mesh/sshcore/types.go`](../../../mesh/sshcore/types.go)（478L）、[`pool_dial.go`](../../../mesh/sshcore/pool_dial.go)（262L）、[`pool_flight.go`](../../../mesh/sshcore/pool_flight.go)（278L）、[`pool_handshake.go`](../../../mesh/sshcore/pool_handshake.go)（272L）、[`pool_lease.go`](../../../mesh/sshcore/pool_lease.go)（337L）、[`pool_retire.go`](../../../mesh/sshcore/pool_retire.go)（132L）、[`pool_scope.go`](../../../mesh/sshcore/pool_scope.go)（396L）：
  - **R4 P1 #1（键不同即不复用）**：将 `bypassOverride` 纳入 `ConnKey`，并在 `newOwnerLocked` 创建 `scopeEpoch` 时一次性写入不可变 `egress`（删除 `BeginBusiness` / `pool_flight.go` 中对共享 `scopeEpoch.egress` 的二次覆写）；`Inherit` 与 `Off` 永不共享 scope。
  - `PruneIdleEgress` 按 `ApplyDirectSSHOverride` 计算真实前后决策（单次 `BypassOff` 空闲连接在全局切换时不受影响）；`RetireRecord` 对比不可变 `e.key.bypassOverride != key.bypassOverride`，避免策略切换期间 `RetireRecord` 阻塞 A→B→A 回切。

### 1.3 `mesh/connsvc/**`（单所有者零拷贝快照、SSH `Recover` 与 OpenSSH 漂移票据 Fail-Closed 拒绝）
- [`mesh/connsvc/preferences_disk.go`](../../../mesh/connsvc/preferences_disk.go)（172L）、[`preferences.go`](../../../mesh/connsvc/preferences.go)（197L）、[`http_env_prefs.go`](../../../mesh/connsvc/http_env_prefs.go)（55L）：
  - 启动先解码最小 `schemaVersion` 信封：无版本旧文件一次性迁移（桌面默认 `bypassTUN: false`），未知高版本（`> 2`，即使含未知 `perHost` 枚举值）不崩溃、内存 fail-closed 并进入 `readOnlyFuture` 不可覆盖状态，普通 `PUT /v1/conn/preferences` 返回 HTTP 403 `policyDenied` 并逐字节保留原磁盘文件。
  - `PUT /v1/conn/preferences` 用 `*bool` 存在性解码三个新增字段：旧客户端省略字段保留已存值，显式 `true`/`false` 正常更新。
  - `preferenceStore` 发布时原子构建不可变 `*bypass.PolicySnapshot`，热路径 `egressSnapshot()` 零锁零 `maps.Clone`。
- [`mesh/connsvc/service.go`](../../../mesh/connsvc/service.go)（285L）、[`business.go`](../../../mesh/connsvc/business.go)（417L）、[`stream_pty_ssh_open.go`](../../../mesh/connsvc/stream_pty_ssh_open.go)（277L）、[`openssh_runtime.go`](../../../mesh/connsvc/openssh_runtime.go)（215L）、[`http_internal.go`](../../../mesh/connsvc/http_internal.go)（411L）：
  - `checkBusinessEgressForDial` 统一校验首次认证（`b.original.IsZero()` → 策略漂移返回 `ErrScopeInvalidated` / 严格违规返回 `ErrRouteUnavailable`）与断线恢复 `Recover`（`!b.original.IsZero()` → 策略漂移返回 `authRequired/configChanged`），`recoveryBusiness` 继承 `egressHostKey`/`egressIsMesh`/`egressOverride`。
  - **R4 P0 #1（OpenSSH 漂移票据拒绝）**：`prepareScopedOpenSSH` 校验当前策略并为 `grant.plan` 写入与 master `scopeEpoch` 一致的不可变 `DialEgressDecision`；`handleOpenSSHDial` 调用 `validateOpenSSHGrantEgress(grant.plan)` 仅校验实时策略是否仍兼容原决策，若策略已漂移则直接 fail-closed 拒绝（`policyDenied`/`ErrScopeInvalidated` 或严格违规 `ErrRouteUnavailable`），绝不在旧 Strict master scope 内改拨 DirectOS 连接。

### 1.4 `mesh/netd/**`（按代次隔离 HTTP/2 & WSS/UDP Relay、统一 UDP 解绑围栏、按需 WSS 自愈与 STUN 矩阵）
- [`mesh/netd/egress_http_transport.go`](../../../mesh/netd/egress_http_transport.go)（159L）、[`conn_preferences.go`](../../../mesh/netd/conn_preferences.go)（179L）、[`conn_runtime.go`](../../../mesh/netd/conn_runtime.go)（200L）、[`daemon.go`](../../../mesh/netd/daemon.go)（3605L）、[`daemon_startup.go`](../../../mesh/netd/daemon_startup.go)（275L）：
  - `egressHTTPTransport` 为每代策略持有独立 `*http.Transport`、活跃连接追踪与 `genCtx`/`genCancel`；`RotatePolicyGeneration()` 同步取消旧代在途 HTTP 拨号并关闭旧代活跃与空闲 TCP/HTTP2 连接。
  - 移除 `daemonEgressPolicy` 基于旧 `session.ServerURL` 的全局 loopback 豁免；`Daemon.refreshNATProbe` 经 `probeNATForDaemon` 调用 `ProbeNATStrict` 记录并暴露 `Daemon.LastSTUNEgressError()`；`errDirectDisabled` 包装 `conn.ErrPrivacyModeConflict`。
- [`mesh/netd/magicsock_egress.go`](../../../mesh/netd/magicsock_egress.go)（442L）、[`magicsock_udp_reconcile.go`](../../../mesh/netd/magicsock_udp_reconcile.go)（383L）、[`magicsock_relay_egress.go`](../../../mesh/netd/magicsock_relay_egress.go)（493L）、[`magicsock.go`](../../../mesh/netd/magicsock.go)（3214L）、[`magicsock_regions.go`](../../../mesh/netd/magicsock_regions.go)（558L）、[`magicsock_oob.go`](../../../mesh/netd/magicsock_oob.go)（365L）、[`magicsock_startup.go`](../../../mesh/netd/magicsock_startup.go)（114L）：
  - **登出凭据不复活**：`forceResetRelayForEgressChange` 在 `regionCfgMu` 内以当前 `regionCfgSeq` 原子排入重解析；`configureRelayRegionsWithContext` 在锁内严格校验 `m.regionCfgSeq == seq && m.lastRegionCfg != nil`，并发 `DisconnectRelay` 推进序列并清空配置（或安装新配置）后永久废止旧任务。
  - **R4 P0 #2 + R5 P0 #1（统一主 UDP 解绑前围栏与发送围栏）**：`unbindUDPSocketLocked` 无论 `supportsBind` 均在 `boundIfIdx > 0` 时执行解绑，并在调用 `setsockopt(..., 0)` 之前预先发布 `qualified4/6 = false` 的围栏快照，消除同代 `RefreshBypassTUNBinding()` 与 `tripBypassGuardImpl` 中先解绑后围栏的发送窗口；覆盖 DirectOS、BestEffort、Strict（含 `!supportsBind` 与无法绑定路径）及 `tripBypassGuardImpl`（Strict 触发 guard 时解绑死物理口并保持 `qualified = false` fail-closed）；`reconcileBestEffortFamilyLocked` 在先前解绑失败（`bound > 0 && !prevQualified`）且重绑失败时保持 `qualified = false`；`checkPrimaryUDPWriteForGen` 在 loopback 快速路径之前先检查 `wantGen` 与脏解绑围栏（`!qualified && boundIf > 0`）。
  - **R5 P0 #2（STUN 每次重试实时校验授权与策略代次）**：`querySTUNOnceWithScope` 在解析前捕获 `wantGen` 与初始策略，区分 `isPublic`（公共 STUN vs 协调服 STUN），并在 450ms 重试窗口前后的**每次**发送前重新校验 `checkSTUNAuthorization`（`AllowPublicSTUN`/`AllowCoordinatorSTUN`/模式与 DNS 策略漂移）且经 `writePrimaryUDPTrackedForGen(..., bypass.EgressSTUN, wantGen)` 强制代次校验。
  - **R4 P1 #2（按需 WSS 自愈）**：`ConfigureRelay` / `ForceReconnectRelay` / `DisconnectRelay` / `runRelayDial` 均清理 `lastRelayEgressErr`/`lastRelayEgressErrGen`；`writeRelayPacketEgress` 返回缓存的严格错误前先执行退避门控的 `triggerAsyncRelayDial(false)`，使物理口恢复/冷却期满后 lazy WSS 自动恢复而无需等待出口代次变更。
  - **R4 P1 #3（UDP Relay 错误生命周期）**：将 `udpRelayStrictErr`/`udpRelayStrictErrGen` 清理内置于 `clearUDPRelayLocked()`，空区域配置不再残留上一次的 `ErrRouteUnavailable`。
  - **R4 P2 #4（零测试专用生产标志）**：彻底删除 `egressAllowPublicLoopbackSTUN`，`ProbeNATStrict` 生产分支无任何测试布尔豁免，统一通过 `egressResolveUDPFn` 传输解析接缝供单测路由。
  - `registerAuxSocket` 拒绝已关闭 socket，`resolveAuxFromAddr` 对已驱逐 `auxZoneMarker` OOB 地址在 `WriteMsgUDP`/`WriteTo` 中返回 `ErrRouteUnavailable`；彻底删除 `MagicSock.bypassTUN` 原子镜像，统一由 `MagicSock.BypassTUNEnabled()` 读取不可变 `udpEgressSnapshot`。

---

## 2. 删了什么 / 收缩了什么

- `mesh/conn/bypass/bypass.go`：`1176 -> 899` 行（`-277L`，删除旧无条件公共 DNS 兜底与重复拨号路径）。
- `mesh/netd/daemon.go`：`3612 -> 3605` 行（`-7L`，删除旧 `dialServerContext`）。
- `mesh/netd/magicsock.go`：`3480 -> 3214` 行（`-266L`，删除 `SetBypassTUN(bool)`、`bypassTUN atomic.Bool` 镜像、`egressAllowPublicLoopbackSTUN` 测试专用生产标志、旧布尔回退 `relayDialer` 闭包及内联 STUN/punch/bypass 实现）。
- `mesh/netd/magicsock_regions.go`：`604 -> 558` 行（`-46L`），4 个既有白名单文件全部同步向下收紧至 `scripts/go-file-size-allowlist.txt`。
- 删除 `mesh/conn/request_builder.go` 中 `step.BypassTUN` 合成 `EgressMode` 兼容路径、`mesh/connsvc/service.go` 重复 `resolveDirectSSHDecision`、`mesh/connsvc/business.go` 重算式 `refreshOpenSSHPlanEgress`、`mesh/conn/bypass/egress_dns.go` 独立 `lookupViaPhysicalDNSServerMode`，以及 `mesh/sshcore` 中 `DialOptions.{EgressMode, AllowPublicDNSFallback}`、`hintForOptions` 与 `Pool.RetireAll()`。

---

## 3. 测试命令与结果摘要

1. 静态门禁、格式化与交叉编译：
   - `git diff --name-only 178936c0 | grep '\.go$' | xargs gofmt -l` → 空输出（本次全部修改/新增 Go 文件均已格式化）
   - `bash scripts/check-go-file-size.sh` → `PASS: Go file size limits (422 non-test files scanned, 68 legacy exceptions).`（全部非白名单新增与修改的非测试 Go 文件均 `<= 493` 行，最大为 `mesh/netd/magicsock_relay_egress.go` 493 行；其余既有非白名单修改文件最大为 `mesh/sshcore/types.go` 478 行）
   - `bash scripts/check-unwired-hooks.sh` → `PASS: All non-allowlisted optional hooks are wired (151 scanned, 139 wired, 12 allowlisted across 825 files).`
   - `go vet -C mesh ./...` → exit 0
   - `GOOS=windows GOARCH=amd64 go build -C mesh ./conn/... ./connsvc/... ./netd/... ./sshcore/...` → exit 0
   - `GOOS=linux GOARCH=amd64 go build -C mesh ./conn/... ./connsvc/... ./netd/... ./sshcore/...` → exit 0
   - `GOOS=windows GOARCH=amd64 go test -C mesh -c -o /dev/null ./conn/bypass` → exit 0

2. 全量 `-race -count=1` 回归测试（最终 R5 代码，51 个变更文件）：
   - `go test -C mesh -race -count=1 ./conn/... ./connsvc/... ./netd/... ./sshcore/... ./mobile/... ./proto/...` → **PASS（exit 0，1m02s，10/10 有测试包通过）**：
     - `ok sshmon/mesh/conn 5.887s`
     - `ok sshmon/mesh/conn/bypass 14.041s`
     - `ok sshmon/mesh/conn/sockopt 4.536s`
     - `ok sshmon/mesh/connsvc 35.788s`
     - `ok sshmon/mesh/connsvc/openssh 4.330s`
     - `ok sshmon/mesh/netd 52.110s`
     - `ok sshmon/mesh/netd/cmd/sshmon-netd 23.563s`
     - `ok sshmon/mesh/sshcore 15.876s`
     - `ok sshmon/mesh/mobile 9.782s`
     - `ok sshmon/mesh/proto 2.295s`

3. 专项安全与可观察行为测试（`go test -C mesh -p 1 -race -v -count=1 ./conn/bypass ./conn ./connsvc ./netd -run "..."`，全部 PASS，32s）：
   - `TestNoOSNetworkMutation`：扫描 `mesh` 下 422 个生产 Go 文件与 10 个 E2E 脚本，零 OS 网络配置修改。
   - **DNS 离线单元测试（依据 `#124 §2 P2 #2` 边界）**：`TestStrictDNSSkipsSystemResolverAndIsolatesModeCache`、`TestStrictSubdomainLocalhostNeverUsesUnboundOSResolver`、`TestObservableZeroPublicDNSLeakAndZeroTUNFallback` 在离线进程内经生产 `lookupViaPhysicalDNSServerWithRuntime` + 本地 UDP/TCP 陷阱验证：Strict 跳过 `systemLookupNetIP`、隔离 `(strict|best, local|public)` 缓存、校验 `bindControl(ifIdx=6, strict=true, EgressDNS)` 精确参数；`*.localhost` 与 DNS 返回 `127.0.0.1`/`::1` 的非 loopback 域名均返回 `ErrRouteUnavailable` 且 0 TCP/UDP 拨号，精确 `"localhost"` 直接字面量拨号 `127.0.0.1`；`AllowPublicDNSFallback=false` 或模拟 DNS 绑定 `EPERM` 时 0 UDP 包到达陷阱，TCP 绑定 `EPERM` 时 0 TCP 建连到达陷阱。（离线单测不通过真实外部物理 NIC 路由 `203.0.113.53:53`。）
   - `TestStrictRouteRejectsNarrowVirtualRoutesAndRequiresPhysicalBind` & `TestStrictMeshUDPBindCheck`：窄 `utun` 路由（`10.0.0.0/8`、`100.64.0.0/10`）在 Strict 下要求物理口绑定，无物理默认出口返回 `ErrRouteUnavailable`。
   - `TestUnsupportedPlatformPreservesStrictIntent` & `TestPlannerAndDialerUseSingleEgressPolicy`：验证不支持绕过平台保留 Strict 意图并返回 `ErrRouteUnavailable`；Strict 下 `ProxyCommand` 在 Planner 与 `DialHop` 均被拒绝且未启动子进程；DirectSSH 覆盖不渗入 Mesh `HOST_SSH`/`SUBNET_TCP`；未规划请求不以 `step.BypassTUN` 覆盖注入的 Strict `EgressPolicy`。
   - `TestPreferencesLegacyMigrationAndFutureSchemaFailClosed`：验证旧无版本文件迁移、只读目录写失败重试、含未知 `perHost` 值的高版本 `schemaVersion=99` fail-closed + PUT 返回 403 `policyDenied` + 原文件逐字节保留、旧客户端省略新字段保留已存值且显式 `false` 可清除。
   - **进程内 SSH `Recover` 与真实 `MasterManager` 测试（依据 `#124 §2 P2 #3` 边界）**：`TestServicePoolPolicyTransitionsAllowActiveCoexistenceAndBlockStaleFirstAuth` & `TestServiceRecoverOpenSSHDialOneShotBypassOffAndToggleBack` 使用进程内 mock SSH TCP 服务端与真实初始化的 `openssh.MasterManager`（本地 stub `ssh` 脚本与临时 `StateDir`）验证：同服务器 `Inherit` 与 `BypassOff` 拥有独立 `ConnKey` 互不污染；专用 `BypassOff` 空闲连接在全局切换后 0 新拨号复用；主动关闭已建连 SSH 的底层 `net.Conn` 使 `pcRec.IsAlive()` 变为 `false` 后切换 `DirectOS -> Strict`，真实 `Recover` 返回 `authRequired/configChanged` 且 0 新拨号；`prepareScopedOpenSSH` 创建真实 Strict `Master` 与 `helperGrant` -> 切换 `Strict -> DirectOS` -> 真实 `handleOpenSSHDial` HTTP 入口拒绝漂移票据（`policyDenied`、0 拨号、`master.Authenticated() == false`）-> 回切 `DirectOS -> Strict` 后 `prepareScopedOpenSSH` 返回全新 `Master`（`Reused == false`）且 `handleOpenSSHDial` 以 `EgressBypassStrict` 拨号，Strict `ProxyCommand` 被 `validateOpenSSHGrantEgress` 拒绝并返回 `ErrRouteUnavailable`。
   - `TestEgressHTTPTransportRotatesActiveConnectionsOnPolicyChange`、`TestDaemonLoopbackSessionDoesNotExemptNewRemoteCoordinatorLogin`、`TestDaemonCoordinationHTTPAndWSDialStrictFailClosed`、`TestMagicSockStrictEgressFailsClosedWithoutOSFallback`、`TestMagicSockPolicySwitchEvictsAuxResetsActiveWSSAndFencesUnbindFailure`、`TestMagicSockLogoutAndPolicySwitchNeverResurrectsRelayCredentials`、`TestMagicSockStrictSameGenRefreshFencesIPv4BeforeUnbind`、`TestMagicSockSTUNRetryRevalidatesAuthAndGeneration`、`TestMagicSockLazyWSSRecoversAfterStrictRefusal`、`TestMagicSockBestEffortAndGuardUnbindFailureFencesWrites`、`TestDaemonRefreshNATProbeSurfacesStrictSTUNError`、`TestObservableMagicSockSTUNRespectsPublicVsCoordinatorPolicy`、`TestMagicSockSTUNIPv6DecouplesCoordinatorFromPublicAuthorization`、`TestRelayOnlyReturnsTypedPrivacyModeConflict`：验证活跃未关闭 HTTP/2 流与在途拨号在 `RotatePolicyGeneration` 中断取消；Strict 同代 `RefreshBypassTUNBinding()` 在解绑 `setsockopt(0)` 返回前（`egressBindStrictFn` 回调内）及 IPv6 确定性屏障阻塞期间均已发布 `qualified4=false` 围栏且 `WriteTo` 返回 `ErrRouteUnavailable`；Strict `!supportsBind` 与 `tripBypassGuard` 均执行解绑并 fail-closed，解绑失败封锁 WAN 与 loopback 发送；BestEffort 解绑失败后重绑另一接口再失败仍保持围栏；旧代 `wantGen` 对 WAN 与 loopback 均返回 `ErrRouteUnavailable`；STUN 450ms 重试窗口内撤销 `AllowPublicSTUN`、将解析出 loopback 的 `DirectOS` 切换至 `Strict`、或保持授权/模式/DNS 策略不变仅经 `OnEgressPolicyChanged()` 推进代次（独立证明 `wantGen` 门控）时第 2 次重试均被阻断（精确收到 `== 1` 包）；有效 24 字节 token 建立真实 UDP Relay 后以确定性同步屏障阻塞重解析至 `DisconnectRelay` 之后，并在安装新端口 `3490` 与新 24 字节 `tokB`（`lastRegionCfg != nil`）后以非取消上下文重放旧 `capturedSeq` 独立验证 `regionCfgSeq != seq` 围栏不覆盖新配置；空区域配置清空残留 `udpRelayStrictErr`；lazy WSS 首次严格拒绝后冷却期满或 `DisconnectRelay+ConfigureRelay`（先确认缓存 `ErrRouteUnavailable`、重配后确认 `IsWSSRelayConnected()==true` 与服务端收到 `"after-reconfig"` 载荷）无需变更出口代次即可自愈恢复；4 组合 `(AllowCoordinatorSTUN, AllowPublicSTUN)` 经非 loopback 主机名走生产 `!isLoopbackSTUNAddr` + `egressResolveUDPFn` 在 4 个真实本地 IPv4/IPv6 STUN 套接字上精确断言每台服务器收到 `== 1` 或 `== 0` 包（强制校验 IPv6，不静默跳过）；Relay-Only 映射 `ErrCodePrivacyModeConflict`。

---

## 4. 范围外边界与冻结威胁模型（`#90 §2`、`#110 §2` & `#124 §2`）

1. **`privacyModeConflict` 控制面路由（`#90 §2`）**：`mesh/netd/control.go` 的完整 Relay-Only HTTP 控制面错误映射归属 `ACC M2-R`（本卡已在传输层完成 `conn.ErrPrivacyModeConflict` 与 `errDirectDisabled` 统一类型化）。
2. **冻结威胁模型边界（`#110 §2` & `#124 §2`，合入时登记 `docs/refactor/BACKLOG.md`）**：在已有代次门控（`egressGen`、`RotatePolicyGeneration` 代次上下文取消、`regionCfgSeq` 序列隔离、`ConnKey` 隔离）基础上，并发偏好更新与已通过检查的在途系统调用之间的亚毫秒级 Go 调度器抢占竞态明确超出 `HARD-P0-5` 验收门禁，合入时登记至 `docs/refactor/BACKLOG.md`。
3. **测试边界（`#124 §2`）**：DNS 离线单测通过生产 `lookupViaPhysicalDNSServerWithRuntime` + 精确 `bindControl` 参数与本地陷阱验证（无真实外网物理口路由）；OpenSSH/Recover 单测通过进程内 mock SSH 断连 + 真实 `MasterManager`（本地 stub `ssh` 脚本）确定性验证。
4. **UI 开关披露**：Swift UI 设置面板对 `meshBypassTUN` / `strictEgress` / `allowPublicDNSFallback` 的显式开关披露归属后续 UI 集成卡。
