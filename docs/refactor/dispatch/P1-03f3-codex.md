你是 Codex，执行 AirTTY 重构任务 P1-03 的 **3f3：结构化拒绝原因（契约 P1-00 §10 Q36）**。

前提：3f2 返工已经完成。授权拒绝已统一映射为不可重试的 `policyDenied`，分类只在 netd hook 边界一处。本步给拒绝加上**原因**，让客户端能显示「共享已被撤销」「授权已于 14:30 到期」这类具体文案。

产品尚无正式用户：**不兼容旧版本对端**，不保留旧的字符串错误路径。

## 先读
1. `AGENTS.md`
2. `docs/refactor/cards/P1-03.progress.md` 末尾的「3f2 返工（Codex）」
3. `docs/refactor/cards/P1-00-interface.md` §10 Q35、**Q36**
4. 拒绝的产生点：`mesh/netd/inbound_streams.go`（`authorizeInboundStream`、`rejectInboundAuthorization`、`rejectUnidentifiedCaller`、`abortRevokedStream`、`errPeerStreamDenied`、`quicErrUnauthorized`），以及共享撤销、到期、设备吊销、策略变更的处理位置
5. 拒绝的消费点：3f2 返工建立的 netd hook 分类函数、`conn.APIError`、SSE `failed` 事件

## 范围

### A. 契约类型
- `proto`：
  - 新增 `DenyReason` 枚举：`notPermitted`、`revoked`、`expired`、`deviceRemoved`、`unidentified`
  - `StreamOpenResponse` 增加 `DenyReason`，以及可选的 `ExpiresAt`、`RevokedAt`
  - QUIC 流级错误码 `0x1401`–`0x1405` 与原因一一对应，双向转换函数只写一处
- `conn.APIError` 增加可选的 `Reason`、`Detail`。JSON 字段名按 Q36。
- **golden 与 `WIRE.md` 需要同步更新**：本卡获准修改与 Q36 相关的部分（`APIError` 结构、`failed` 事件示例），其他不动。

### B. 产生端（对端 netd）
- 每个拒绝点都必须给出明确原因，**不得**兜底成 `notPermitted` 了事。逐一列出拒绝点及其原因。
- 开流被拒：返回 `StreamOpenResponse{OK:false, DenyReason, ...}`。
- 流中途撤权：
  - PTY 用控制帧发送原因后关闭（帧格式写入结果）。
  - 其余流用 `CancelRead/CancelWrite(StreamErrorCode)`，只终止该流。
  - 只有 `deviceRemoved`/`unidentified` 允许关闭整条 QUIC 连接。
- 删除 `errors.New("unauthorized caller: ...")` 这类靠字符串传递拒绝的做法，以及 `quicErrUnauthorized` 这个笼统错误码。

### C. 消费端
- 3f2 返工的 hook 分类函数从响应字段、流错误码或 PTY 控制帧读出原因，填入 `APIError.Reason/Detail`。
- SSE `failed` 事件与 HTTP 错误体携带这两个字段。
- 接收端不得解析错误字符串。

### D. 测试
- 五种原因端到端各一例，覆盖开流被拒和流中途撤权两种时机。PTY、monitor、SFTP 至少各覆盖一次中途撤权。断言：
  - SSE `failed` 的 `code=policyDenied`
  - `reason` 正确
  - `expired`/`revoked` 时带时间
  - 流在 3 秒内结束
- 同一 QUIC 连接上有两条不同授权的流时，撤销其中一条授权，另一条不受影响。
- 未知原因值按 `notPermitted` 处理。

## 硬性要求
- `connsvc` 不依赖 `netd`/`mobile`；锁序不变；文件 ≤500 行，函数 ≤80 行；`go.mod` 不变；不碰 `App/**`、`Packages/**`；不修改系统网络配置；不 commit。
- 不得为通过测试而放宽断言。拿不准的地方停下写进结果。

## 自查（写进结果）
1. 所有拒绝点及其原因的清单。有没有拒绝点无法确定原因？
2. 原因与错误码的转换、拒绝分类是否各只有一处？
3. 有没有更好的做法？

## 验收
在 `mesh/` 下：
```sh
export GOSUMDB=off GOTOOLCHAIN=local GOFLAGS=-mod=mod GOPATH=$PWD/../.build/gopath GOMODCACHE=$PWD/../.build/gopath/pkg/mod GOCACHE=$PWD/../.build/gocache GOPROXY=off
gofmt -l conn connsvc frame ptyhost internal netd mobile sshcore proto cmd
go vet ./... && GOOS=windows go vet ./connsvc/... ./ptyhost ./netd ./internal/... ./frame ./sshcore && GOOS=linux go vet ./connsvc/... ./netd ./sshcore
GOOS=ios GOARCH=arm64 CGO_ENABLED=0 go build ./connsvc/... ./conn/... ./mobile
go test -race -count=1 ./...
go test -race -count=3 ./connsvc/... ./netd/...
cd .. && ./scripts/check-go-file-size.sh && ./scripts/check-unwired-hooks.sh
```

## 交付
在 `docs/refactor/cards/P1-03.progress.md` 末尾追加「3f3（Codex）」一节，写明：
- A–D 各自的改法
- 拒绝点与原因清单
- 删除的符号
- golden 与 WIRE 的改动
- 自查三问的回答
- 测试输出摘要

race 日志写到 `docs/refactor/phase-1-evidence/p1-03f3-race.log`。
