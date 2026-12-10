你是 Codex，执行 AirTTY 重构任务 P1-03 的 **3b：`mesh/connsvc` 骨架**。

## 先读（按顺序）
1. `AGENTS.md`（规则；本任务你负责 `mesh/**`、`scripts/*.sh` 中 Go 相关的部分）
2. `docs/refactor/cards/P1-00-interface.md`：契约。§3 是路由表，§7–§10 是裁定，冲突时以后面的裁定为准
3. `docs/refactor/cards/P1-03-arch.md`：已批准的架构，重点是 §1 规则、§4 connsvc、§6 执行顺序
4. `docs/refactor/cards/P1-03.progress.md`：3a 已完成，从这里接着做
5. 现有实现：`mesh/conn/*`（Planner、Dialer、TrustStore、Broker、Lifecycle、wire.go 中的契约类型）、`mesh/netd/native_ssh.go`（旧 `/v1/ssh/*` 处理函数）、`mesh/netd/conn_runtime.go`、`mesh/conn/contract_test.go`、`mesh/conn/testdata/contract/`（68 个 golden）

## 目标
新建 `mesh/connsvc`：一个**不依赖 `netd.Daemon`** 的连接服务，提供 `/v1/conn/*` 的**管理面**，挂到 netd 控制 socket 上。iOS 的 cbridge 将在 3e 挂同一个服务，所以服务里不能出现 macOS 专有假设，宿主差异全部通过 `Hooks` 注入。

## 范围（只做这些）

### 1. 服务与宿主注入
- `connsvc.Hooks` 按 P1-03-arch §4 的定义实现，字段可按实际需要微调，但不能引入对 `netd` 的依赖。
- 依赖方向：`proto ← frame ← conn ← ptyhost/connsvc ← netd/mobile`。connsvc 不得 import netd 或 mobile。
- `connsvc.New(Hooks) (*Service, error)`、`(*Service).Close()`、`(*Service).Handler() http.Handler`。`Handler` 负责注册本步的全部路由；路径前缀 `/v1/conn/`。
- 服务内部组装 P1-02 已有的 `conn` 组件（Planner、TrustStore、PromptBroker、Lifecycle、连接池），不要重写。

### 2. 会话表 `sessions.go` 与票据 `tickets.go`
- 会话表：sessionId → kind、target、plan、当前 RouteInfo、当前状态、关闭函数。sessionId 由服务生成（契约 §7 #7）。
- 票据：`POST /v1/conn/ticket` 签发**单次**票据，响应为 `{ticket, sessionId, expiresAt, plan}`。TTL 沿用旧 `/v1/ssh/ticket` 的值。提供内部方法 `Consume(ticket)`，供 3c 的 stream 处理函数使用：只能成功消费一次，过期作废。本步**不注册** `GET /v1/conn/stream/{kind}`（3c 再加），不要留占位路由。

### 3. 事件流 `events.go` + `http_events.go`（SSE，技术选型 T1 已批准）
- `GET /v1/conn/events`，`Content-Type: text/event-stream`。
- 事件类型 `prompt`、`promptClosed`、`route`、`state`，载荷与 golden `events.*.json` 一致。
- 事件 id 全局单调递增；保留最近 256 条的环形缓冲。
- 客户端带 `Last-Event-ID` 且该 id 仍在缓冲内时，补发其后的事件；不带 id，或 id 已超出缓冲时，先发一份**快照**（当前所有未关闭的 prompt，以及每个会话当前的 route 和 state），再转实时。
- 慢订阅者不得阻塞发布方：每个订阅者有界队列，溢出就断开该订阅者，客户端用 `Last-Event-ID` 重连补发。
- 可以每 15 s 发一行 SSE 注释（`: keepalive`）作为心跳。
- 事件来源：`PromptBroker`（prompt、promptClosed）和 `Lifecycle`（`SubscribeAllRoutes`、`SubscribeAllStates`）。

### 4. 管理类路由（请求和响应以 golden 为准，解码时拒绝未知字段）
| 路由 | 说明 |
| --- | --- |
| `POST plan` | Planner 生成 RoutePlan |
| `POST ticket` | 见第 2 点 |
| `POST prompts/{id}` | 应答、取消、challenge 的回答交给 Broker |
| `GET/POST/DELETE trust` | §7 #12 的语义（`source="user"` 只读；遇到 changed 且 `replace=false` 时返回错误） |
| `POST environment` | wake、sleep、networkChanged，交给 Lifecycle |
| `GET/PUT preferences` | 经 `Hooks.Preferences` / `UpdatePreferences`，整体替换；响应带 `bypassTUNSupported` |
| `POST sessions/{id}/close`、`POST sessions/{id}/reconnect` | 会话表 + Lifecycle（`CloseSession`、`ReconnectNow`）；会话不存在时按契约返回 `sessionNotFound`，不可重试 |
| `POST servers/{serverId}/evict` | 关闭该主机的空闲池化连接，不影响活动会话 |
| `cwd`、`test`、`keygen`、`deploy-key`、`GET agents`、`forwards/status`、`forwards/sync` | 语义与旧 `/v1/ssh/*` 相同 |

**不能复制业务逻辑**：旧 `native_ssh.go` 里与 Daemon 无关的逻辑（test、keygen、deploy-key、cwd、agents、forwards 等），要**搬**进 connsvc（或它所依赖的 conn / sshcore），旧的 `/v1/ssh/*` 处理函数改为调用搬过去的实现，同一段逻辑只能有一份。旧路由本身留到 3f 统一删除，本步不删。

### 5. HTTP 公共部分 `http_util.go`
JSON 解码拒绝未知字段；错误统一用契约的 `APIError`（见 `error.response.json`），可重试性和状态码按 P1-00 映射。错误消息不得包含密钥或口令（§8 Q20）。

### 6. 接入 netd
- 新文件 `mesh/netd/connsvc_hooks.go`：用 Daemon 的能力构造 `connsvc.Hooks`（对端查询、子网拨号、偏好等，复用 `conn_runtime.go` 中的现有函数），`Hooks.PTYHost` 传入 `d.ptyManager`。
- 在 `registerControlRoutes` 中把 `Service.Handler()` 挂到 `/v1/conn/`；Daemon 关闭时调用 `Service.Close()`。
- 控制 socket 现有的鉴权同样适用于 `/v1/conn/*`，不能绕过。

### 7. 契约测试接到真实 handler
新增 `mesh/connsvc/contract_test.go`（可按主题拆成多个文件）：用 fake Hooks 构造 Service，把 `mesh/conn/testdata/contract/` 下与本步路由相关的每个 `*.request.json` 发给真实 handler，要求：
- 响应能按契约类型严格解码（拒绝未知字段）；
- 字段集合与对应的 `*.response.json` 一致；
- `events.*.json` 的每种事件都能从 SSE 实际读到，并按契约严格解码；
- `error.response.json` 覆盖至少一种错误路径。
另外针对以下行为写单元测试：票据单次消费与过期、SSE 的 `Last-Event-ID` 补发、超出缓冲时发快照、慢订阅者被断开而发布方不阻塞、会话不存在返回 `sessionNotFound`。
与 stream 相关的 golden（`stream.*`、`pty-session-control.json`）留给 3c，在结果中列出。

## 规则
- 非测试文件 ≤500 行，函数 ≤80 行；`./scripts/check-go-file-size.sh` 必须通过。新文件不要加 allowlist。
- **不引入任何新的第三方依赖**（go.mod 不变）。如果确实需要新库、新协议或新 IPC 形式，停下来写进结果文件，由用户确认（项目规则：核心技术选型必须先跟用户确认）。
- 不改现有测试的断言；不碰 `App/**`、`Packages/**`；不改契约（golden、`conn/wire.go` 的类型）。发现契约有问题，写进结果文件，不要自行修改。
- 不修改系统网络配置；不上传；不 commit、不 push、不建分支。
- 范围外的问题写进 `docs/refactor/BACKLOG.md`。
- 私有函数不加项目前缀；`xxxLocked` 表示调用方全程持锁，函数内部若释放锁，名字要写明（如 `...AndUnlock`）。

## 环境（在 `mesh/` 下）
```sh
export GOSUMDB=off GOTOOLCHAIN=local GOFLAGS=-mod=mod GOPATH=$PWD/../.build/gopath GOMODCACHE=$PWD/../.build/gopath/pkg/mod GOCACHE=$PWD/../.build/gocache GOPROXY=off
```
netd 和 mobile 的集成测试要绑定本机端口；在沙箱内被拒绝时，到沙箱外跑。

## 验收（全部通过，输出摘要写进结果）
```sh
cd mesh
gofmt -l conn connsvc frame ptyhost internal netd mobile      # 无输出
go vet ./... && GOOS=windows go vet ./connsvc ./ptyhost ./netd ./internal/... && GOOS=linux go vet ./connsvc ./netd
go test -race -count=1 ./conn/... ./connsvc/... ./ptyhost/... ./netd/... ./mobile/...
cd .. && ./scripts/check-go-file-size.sh && ./scripts/check-unwired-hooks.sh
```
已知且与本任务无关：`GOOS=windows go vet ./mobile` 失败（`SFTPOpenRequest` 只定义在 unix 文件里）；`server/relay.go` 和 `server/udp_relay.go` 未经 gofmt。

## 交付
在 `docs/refactor/cards/P1-03.progress.md` 末尾追加「3b（Codex）」一节，包括：
- 新增和修改的文件（每个文件的行数与职责）
- 从 `native_ssh.go` 搬出的逻辑，以及旧处理函数改为调用哪里
- 路由清单与对应的 golden
- 测试命令与输出摘要
- 留给 3c 的事项
- 未完成项

race 测试日志写到 `docs/refactor/phase-1-evidence/p1-03b-race.log`。
