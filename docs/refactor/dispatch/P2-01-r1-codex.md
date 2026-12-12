你是 Codex，执行 AirTTY 重构任务 **P2-01 返工（第 1 轮，也是唯一一轮）**。审查意见见 `docs/refactor/cards/P2-01.review.md`；契约 `docs/refactor/cards/P2-00-interface.md` §8.2、§8.3 已按审查与用户裁定更新（访客隔离、共享期限、shell 代次、输入未送达）。

**执行方说明**
- 工作区里是 P2-01 未提交的完整实现，另有 Claude 已应用的旧测试迁移补丁（`mesh/netd/agent_broker_control_test.go`、`daemon_status_test.go`）。保留这些改动，在其上修改。不要 commit。
- 允许修改：原卡允许的全部目录（`mesh/ptyhost/**`、`mesh/connsvc/**`、`mesh/conn/**`、`mesh/proto/**` PTY 相关、`mesh/netd/` PTY 相关文件及其测试、`Packages/SSHMonKit/Sources/SSHMonCore/Connection/**`、`SSHMonCore/Testing/**`、SSHMonCoreTests 连接测试），以及本卡新增的 `scripts/build-netd-fixture.sh`、`scripts/test-all.sh`、`App/Tests/SSHMonAppTests/AirTTYNetdKillTests.swift`（只限与本卡行为相关的断言）。
- 不得修改 `Packages/SwiftTerm/**`、`Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**`、契约。构建目录用 `.build/p2-01-r1*`。

## 1 · 访客隔离（用户裁定）
- 访客（`IsGuest`）只能看到、附着、重命名、结束**自己**开的会话：同一 `grantID` 且同一访客账号。同一共享码的其他访客互不可见。主人规则不变（看全部、能改名和结束、不能附着共享会话）。
- 每份共享 8 个会话的上限不变（按共享计数）。
- 「没有 shareID 的旧票据」分支：确认当前所有 grant 是否都来自共享码。若是，删除该分支；若团队授权等确实不带共享码，改写注释说明它是现行路径并按本条规则隔离。在结果中说明结论与依据。
- 更新 `TestPTYAccessByOpenerAndCaller` 决策表：增加「同一共享码的另一位访客」一列，四项操作全部拒绝。

## 2 · shell 代次（契约 §8.3）
- `ptyhost.Session` 持有 `shellGeneration`（新建为 1，`ShellReplaced` 时加 1）。写入 `session` 控制帧、`shellReplaced` 控制帧与 `PTYSessionInfo`；golden 与 `WIRE.md` 同步。
- Swift：`AirTTYTerminalAttachedInfo` 与 `AirTTYPTYSessionInfo` 带上代次；`AirTTYPTYActivity` 排队时记下代次；`AirTTYPTYAttachments.attach` 只有 ID 与代次都相同才转移排队输入，否则 `.discarded(bytes:)`。
- 测试（Go + Swift 各至少一个）：客户端脱离 → SSHCore 换 shell → 续接同一 ID，旧输入不得到达新 shell，客户端收到丢弃提示。

## 3 · 共享期限未知（契约 §8.2）
- 共享会话截止时间取授权票据期限与共享目录期限中较早者。两者都未知时，最后一个附着方离开即结束该会话（不进入无附着托管）。期限之后变为已知时按已知期限处理。
- 测试：期限未知 → 附着方全部离开 → 会话结束；期限已知 → 离开后保留到期限。用注入时钟，不得 sleep。

## 4 · 输入未送达不得静默（契约 §8.3）
- `sshCorePTY.Write` 没有连接时返回错误，不再返回成功。
- `ptyhost` 写入失败时，向该附着方发控制帧 `{"type":"inputDropped","bytes":N}`；删除 `attach_input.go` 中的 `_, _ = s.pty.Write(...)`。
- Swift：`inputDropped` 映射为 `AirTTYPTYInputEvent.discarded(bytes:)`。golden 与 `WIRE.md` 同步。
- 测试：SSHCore 断线窗口内写入 → 附着方收到 `inputDropped`，客户端产生丢弃提示。

## 5 · 测试替身归位
- `Connection/FakePTYSessionService.swift` 移到 `SSHMonCore/Testing/`，仍为 `#if DEBUG`。

## 6 · 真实 netd 测试必须用当前源码
- 新增 `scripts/build-netd-fixture.sh`：从当前 `mesh/` 源码构建 `sshmon-netd` 到 `.build/netd-fixture/`，并让 `connection-ssh` 在同目录就位（沿用现有夹具的来源，说明它从哪里来）。
- `scripts/test-all.sh` 在 App 测试前调用它；未显式设置 `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR` 时指向 `.build/netd-fixture`。
- 不得改系统网络配置；脚本只写 `.build/`。

## 验收（追加到 `P2-01.result.md` 的「返工 1」）
- `cd mesh && go vet ./... && go test ./...`（原工作区，不用副本）
- `cd mesh && go test -race -count=1 ./ptyhost/... ./connsvc/... ./netd/...`（沙箱外）
- `swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-01-r1-spm`
- `./scripts/test-all.sh`（**不设**夹具环境变量，验证新脚本自动构建；原工作区直接跑，不得用副本）
- 每项给出命令与输出摘要；第 1～4 项的新测试逐个列名。
