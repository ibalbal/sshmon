# 分卡 · Go 端（原 R1-W）检查点 3

先读并遵守 `/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-09-R12-rework1-cp3-codex-common.md`（以下称「公共说明」）。

- 只写：`mesh/**`、`scripts/e2e/**`，以及证据 / 报告 `docs/refactor/phase-2-evidence/p2-09-r12-rw1-R1W-*`（沿用 R1W 前缀）。不得改 `App/**`、`Packages/**`（另一个 Codex 进程在改 Swift）、`scripts/test-all.sh`、`scripts/lib/**`、其他 `docs/**`、`mesh/go.mod` 的 go 版本行。
- 你改动 K2/K4 类型或 golden 时，必须同步更新交接文件 `docs/refactor/phase-2-evidence/p2-09-r12-rw1-R1W-k24-types.md` 的「变更记录」（Swift 端按它实现）。

## 中断时已知进度
Claude 子代理在检查点 3 中途停下（最后一句：「Now the carrier tests.」）。已出现的改动包括：`mesh/conn/p2_09_rw1_k24_wire_test.go`、`mesh/connsvc/p2_09_rw1_cp3_carrier_test.go`、`mesh/conn/lifecycle.go`、`mesh/proto/control_protocol.go`、多处 connsvc 流测试、p2-11 hello golden 与新 golden `p2-09/hello.response.authOutcomeMissing.json`，以及（据早先迹象）`p2_09_rw1_cp3_route_test.go`。真实 netd 已在 exec 首帧前发 auth 帧 5。请自行核对哪些已完成、哪些测试已 GREEN。

## 检查点 3 任务（Go）
1. **K2 路由判定**：按实际 `kind` 的 `PlanFor`；409 `needsSSHAuthorization`（零 ticket / session / Pending / 凭据容器 / 提示 / 拨号 / 材料读取）；有明确跳板链的 HOST_SSH 跳过探测。**主代理裁定（检查点 2）**：Planner 零原始材料；无证明的路由探测无法仅凭非敏感信息判定引擎时按「需要本机 SSH」返回 409；带 Offer 的新认证在已授权的认证阶段可检查私钥判定 FIDO2 并改用 OpenSSH（维持冻结的显式引擎与 FIDO2 优先级）；Handle 借用沿用授权固定的引擎、不读私钥。需行为测试：无 `.pub` 的 FIDO2 密钥在 Offer 新认证下走 OpenSSH；路由探测零私钥读取。
2. **K3 peer 卸载**：Offer Void 且签票前清除材料，材料不进 ticket / session / 对端；Handle 校验不消耗；K2-5 竞态单独覆盖。
3. **K4 各承载位置**：PTY `session` 字段、exec 帧类型 5、monitor `kind:"auth"` 首行（保留、不可由远端 / peer 注入）、SFTP 状态事件（仅在处置后、仅对 Offer 请求；SSE 重连与快照可重放）、维护操作 2xx JSON；发布点规则（交付前结束则撤销本次新建授权）；能力 `conn.authOutcome`；Recover 的 `passwordAccepted` / `hopPasswordAccepted` 恒为 false（检查点 1 裁定，确认 wire 上也如此）。
4. **K6**：`authRequired.reason`（transportRecovering / transportUnavailable / configVersionChanged / credentialsRequired）；借用遇 Suspended 的有界等待恢复；恢复与新认证协调；WIRE.md「configVersion 不符 → 403」改为 `authRequired(configVersionChanged)`。
5. **K10-2/3**：golden（含反向）与 `mesh/conn/WIRE.md` 全部同步；跨端 wire 序列集成测试的 Go 侧（exec 帧 5、monitor 首行顺序、缺失 / 重复 / 乱序结果）。
6. 核实无 ServerID 且无修订的 OpenSSH ControlMaster 空记录不出现在任何需授权路径上（有则修正并测试）。
7. `scripts/e2e/` 迁移到新契约（检查点 0a 发现：5 个 TestConnScripts 在 `/ticket` 返回 400 invalidRequest），`scripts/e2e/selftest.sh` 通过（真实 OpenSSH；日志放 `p2-09-r12-rw1-R1W-cp3-e2e.log`）。

## 通过条件（Go 部分，返工卡检查点 3）
peer 卸载零取材、材料不进 ticket / session / 对端；SFTP 无 Offer、借用 SFTP、SSE 重连与快照恢复、终态先到、101 后授权失败均不重放；monitor 保留行不可由远端 / peer 注入；跨端 wire 序列测试；能力缺失零取材；`go vet ./...` 通过；`go test -race -count=1 ./...` 全部包 ok；`./scripts/check-go-file-size.sh` PASS；`scripts/e2e/selftest.sh` PASS。

## 报告
`docs/refactor/phase-2-evidence/p2-09-r12-rw1-R1W-cp3.md`。
