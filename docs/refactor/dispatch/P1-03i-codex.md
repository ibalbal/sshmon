你是 Codex，执行 AirTTY 重构任务 **P1-03i：SSH 引擎默认自动、可按主机覆盖，并返回结构化原因（P1-00 §10 Q48 的 Go 侧与 Swift 契约）**。

**执行方说明**：本步获准修改 `mesh/**`（`conn`、`connsvc`、`sshcore` 的 `ProbeReport`、`proto` 及其测试、`mesh/conn/WIRE.md`、golden），以及 `Packages/SSHMonKit/Sources/SSHMonCore/Connection/**` 中与 Q48 对应的 Swift 契约类型、`ConnectionClient` 的实现、`FakeConnectionService` 和契约测试。不得修改 `App/**`（App 侧接线在 5c-2）、`Packages/SwiftTerm/**` 和 P1-00。工作区是干净的。不要 commit。
产品尚无正式用户：不兼容旧版本，旧写法直接删除。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-00-interface.md` §10 **Q48**（本卡依据），以及 §8 第 4 条、Q35、Q47
3. `mesh/conn/planner.go`（`detectOpenSSHFallback`、`formatPlanReason`）、`mesh/conn/sshconfig.go`（`requiresOpenSSHFIDO2`）、`mesh/conn/WIRE.md`

## 现状（已核实）
- `planner.go`：默认使用 `EngineSSHCore`；`detectOpenSSHFallback` 返回的触发条件不为空时改用 `EngineOpenSSH`，平台不支持时返回 `ErrOpenSSHUnsupported`。触发条件是自由文本（`"ProxyJump"`、`"FIDO2/sk-key"`、`"GSSAPIAuthentication"`、`"PKCS11Provider"`），经 `formatPlanReason` 拼进 plan reason 字符串。
- `Target` 没有引擎字段；`RouteInfo.Engine` 已存在；`/v1/conn/test` 的响应是 `sshcore.ProbeReport`，其中没有引擎信息。
- 错误码 `opensshRequired`、`opensshUnsupported` 已存在。

## 范围

### 1. 原因码
- 在 `conn` 中定义 `EngineReason` 枚举：`proxyJump`、`fido2`、`gssapi`、`pkcs11`、`platformUnsupported`、`meshPeer`。`detectOpenSSHFallback` 改为返回 `[]EngineReason`（按固定顺序去重）。plan reason 字符串中的 OpenSSH 部分改由原因码生成，不再另外维护一份自由文本。
- 原因码进入 wire（JSON 字符串）。解码到未知值时按协议错误处理；Swift 侧同样如此。

### 2. `Target.engine`
- 增加 `Engine EnginePreference`（`json:"engine,omitempty"`），取值为 `auto`、`sshcore`、`openssh`，空串等同 `auto`，其他值返回 `invalidRequest`。
- planner：
  - `auto`：保持现有行为。
  - `sshcore`：原因列表不为空时，返回 `opensshRequired`，`detail` 中放原因码（JSON 数组）。
  - `openssh`：平台没有 OpenSSH 时，返回 `opensshUnsupported`，原因为 `platformUnsupported`；否则用 OpenSSH，即使原因列表为空。
  - Mesh 原生对端（`peerService == peer`）只接受 `auto`，其他值返回 `invalidRequest`，原因为 `meshPeer`。
  - 强制选择失败时，不得改用另一个引擎。
- 连接身份（Q47 的 `ConnectionFingerprint`）：强制使用 OpenSSH 和使用 sshcore 本来就分别由两套连接管理器负责，不需要把 `engine` 加进指纹；在结果中说明理由。

### 3. `POST /v1/conn/engine-options`
- 请求为 `{target}`；响应为 `{auto: {engine, reasons}, sshcore: {available, reasons}, openssh: {available, reasons}}`。只解析本地 ssh_config 和平台能力，**不发起任何网络连接**（用测试证明：拨号器和 DNS 解析都不会被调用；如果 planner 当前需要解析 IP 来判断 LAN 路由，引擎判断要与它分开）。
- 加入 WIRE.md、契约 golden 和 connsvc 路由。iOS 和 MAS 的 cbridge 走同一个 HTTP 服务，不需要额外处理。

### 4. 运行中可见
- `/v1/conn/test` 的报告增加 `engine`（实际使用的引擎）和 `engineReasons`。如果 `ProbeReport` 只服务于连接服务，就直接加字段；如果另有用途，在 `conn.TestResponse` 中组合，不要修改其他调用方的语义。
- `RouteInfo.Engine` 保持不变。

### 5. Swift 契约（`SSHMonCore/Connection`）
- 增加 `AirTTYEnginePreference`（`auto`、`sshcore`、`openssh`）、`AirTTYEngineReason`（6 个值，未知值解码失败）、`AirTTYEngineOptions`；`AirTTYTarget` 增加 `engine`（默认 `.auto`）；`AirTTYProbeReport` 增加 `engine` 和 `engineReasons`。
- `ConnectionMaintenanceService` 增加 `engineOptions(target:) async throws -> AirTTYEngineOptions`，由 `ConnectionClient` 实现，`FakeConnectionService` 同步。
- 契约测试回放 Go 的 golden。

## 硬性要求
- Go 文件行数门禁和 Swift 文件 500 行上限都要通过；不修改系统网络配置；不 commit；不修改 P1-00。
- 不得出现「强制失败时自动换引擎」之类的兜底，不得保留自由文本原因的旧路径。
- 扫描零命中：`git grep -n '"FIDO2/sk-key"\|"GSSAPIAuthentication"\|"PKCS11Provider"\|"openssh fallback: "' -- mesh/conn`

## 自查（写进结果）
1. 三种取值在「需要 OpenSSH / 不需要」×「平台有 / 没有 OpenSSH」×「Mesh 对端 / 普通主机」各组合下的结果表。
2. `engine-options` 不发起网络连接的证明方法。
3. 还有没有补丁写法？有没有更好的设计？

## 验收
```sh
cd mesh && go vet ./... && go test ./... && cd ..
swift test --disable-sandbox --build-system native --package-path Packages/SSHMonKit --scratch-path .build/spm-sshmonkit
./scripts/check-go-file-size.sh && ./scripts/check-apple-standards.sh
```
- 端到端：用本机 SSH 夹具，经真实 netd 验证三件事：`engine-options` 对普通主机返回 `auto → sshcore`；在 ssh_config 中加入 `GSSAPIAuthentication yes` 后返回 `auto → openssh`，并给出 `gssapi` 原因，此时强制 `sshcore` 得到 `opensshRequired`；强制 `openssh` 时，PTY 能正常打开，route 中的 `engine` 为 `openssh`。日志写到 `docs/refactor/phase-1-evidence/p1-03i-e2e.log`。

## 交付
- 在 `docs/refactor/cards/P1-03.progress.md` 末尾追加「3i（Codex）」一节。
- 日志写到 `docs/refactor/phase-1-evidence/p1-03i-test.log`。
