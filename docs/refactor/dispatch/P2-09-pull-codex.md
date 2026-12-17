# P2-09 契约 v2 实施（Codex，用户 2026-12-16 指定）

## 共同规则（每一段都适用）
- 唯一规格：`/Users/y/data/ios/sshmon/docs/refactor/cards/P2-09-pull-contract.md`（冻结；有疑问在报告里提出，不得自改契约）。背景：同目录 `P2-09-redesign-pull.md` §8–9，及你的评审 `dispatch/P2-09-redesign-pull-codex.last.md`。
- 工作区 `/Users/y/data/ios/sshmon-wt/p2-09`（含返工 1 未提交代码；其快照在主仓 `.build/snapshots/`）。只写本段归属文件；不要读 `.git`；不提交。
- 不打补丁：新实现 → 迁移全部调用方 → 删除旧实现（AuthGrant / Offer / Handle / authOutcome / 授权退役等），删除的符号写进报告。零假按钮。绝不修改系统网络配置。
- Go 1.25：`source scripts/lib/go-toolchain.sh && sshmon_use_go_toolchain "$PWD"`。
- 每个新语义都要确定性测试（屏障 / 注入，不用 sleep 赌时序）；先写能复现旧缺陷的 RED，再 GREEN。
- 同一时刻只有你在写工作区。磁盘紧张（约 6 GB），复用已有 `.build`。
- 完成后写 `docs/refactor/phase-2-evidence/p2-09-pull-<段>.md`（做了什么、删了什么、测试命令与结果、未完成项、对契约的疑问），然后停止。

## 省额度规则（用户要求，优先于其他习惯）
- 只读与本段相关的文件；用 `rg -n` 定位后按行号读片段，不整文件通读大文件，不读日志全文。
- 不重复读已读过的文件；不把大段代码或输出粘回对话。
- 测试只跑本段定向用例（`-run` 精确匹配）；整包 `-race` 只在本段最后跑一次。
- 不做本段范围外的重构、改名、格式化；报告控制在 1 页。
- 每段拆成更小的子段（如 D1a、D1b），做完一个子段就写报告并停止。

## D1 · Go 连接作用域与认证核心（G1 + G2）
归属：`mesh/sshcore/**`、`mesh/conn/request_builder.go`、`mesh/conn/sshconfig_fido2.go`、`mesh/conn/target*.go`、`mesh/conn/proxyjump.go` 及它们的测试。
**D1a**（第 1、2、5 项）→ 报告 `p2-09-pull-D1a.md` 后停止；**D1b**（第 3、4 项）另行派发。
1. ConnKey（契约 §2）与作用域：代次、传输集合、业务所有者、单飞 flight（独立 context、参与者计数、最后参与者退出取消拨号禁止提交）。
2. 作废（锁内推进代次 / 摘除 / 封闭，锁外关闭）；传输提交边界；业务提交边界 API（channel / SFTP / listener 登记失败即关闭）。
3. 拨号时的取材接口：sshcore 定义 `CredentialSource`（按端点、按 need 请求，返回结构化结果），不再接收预读材料；删除 `DialCredentials` 等预读路径。
4. 认证核心修复：握手结束全部材料引用解除（含已发送 / 已拒绝 / 已接受候选与回调，测试证明）；`authMethod=password` 必须有被接受的密码因子；候选级归属不按文本去重；未知单问题挑战不当 OTP；外部证书同路径变化进入声明；跳板转运比较实际证书。
5. 恢复：原身份证明、与新建共享拨号时的身份核验。
验收：`go vet ./...`、`go test -race ./sshcore/... ./conn/...` 通过（connsvc 编译失败可暂留，报告说明）；状态机门中与 sshcore 相关的屏障测试。

## D2 · Go 提供者、业务编排、删除授权协议（G3 + G4）
**拆分**：**D2a** = 前置项 + 第 1 项（报告 `p2-09-pull-D2a.md`）；**D2b** = 第 2、3 项。
**前置项（D1b 补强，允许改 `mesh/sshcore` 测试及必要实现）**：材料释放须证明**不可达**而非字段为空——材料放入专用持有对象，用 `weak.Pointer` + `runtime.GC()` 证明：经进程内 SSH 服务器完成一次真实握手（成功、密码被拒、取消三种）后，在 `ssh.Client` / ClientConfig 仍存活时，持有对象已被回收。
归属：`mesh/conn/prompts*.go`、`mesh/conn/prompt_events*.go`、`mesh/conn/wire*.go`、`mesh/conn/trust*.go`、`mesh/conn/testdata/contract/**`、`mesh/connsvc/**`（除 openssh、转发维护文件）、`mesh/netd/**`、`mesh/WIRE.md` 或等价文档。
1. provider 登记与定向投递（契约 §4），全部提示定向；应答 provider 校验；`credential` 提示与 `authResult`；供材结构化结果。
2. 业务入口改为无材料请求；ticket 改为业务所有者入口；peer / guest / 卸载零取材（§5）；维护操作错误语义（§9）。
3. 删除 AuthGrant 注册表、授权头、预撤销、容量 503、409、authOutcome 各承载位、恢复权分组、旧能力；协议版本与能力（§10）；golden 与 WIRE 更新。
验收：`go vet ./...`、`go test -race ./...`（除 D3 范围外全绿）、`scripts/e2e/selftest.sh`、状态机门中 ticket / channel / 恢复提交 / 双 provider 抢答 / peer 零取材测试。

## D3 · Go 转发与 OpenSSH（G5 + G6）及 Go 收尾
归属：`mesh/sshcore/portforward*.go`、`mesh/connsvc/maintenance*forward*.go`、`mesh/connsvc/openssh/**`、`mesh/connsvc/helper_grant.go`、`openssh_runtime.go`、`http_internal.go`、`stream_pty_openssh.go`、`scripts/e2e/**`。
1. 转发：已建立流跑完、新入站新配置、作废后零重拨、恢复后重同步可用。
2. OpenSSH：master / ControlPath / helper 归作用域；askpass 走定向 provider；启动中作废、迟到 ready、旧 socket；MasterKey 不依赖原始材料。
3. Go 删除审计（grep 证明旧符号为零）、真实 sshd 专项（`AIRTTY_P209_REQUIRE_REAL_SSHD=1`，覆盖并发只认证一次、作废、恢复身份）。
验收：`go test -race ./...` 全绿、e2e selftest、真实 sshd 日志无 SKIP。

## D4 · Swift 共享客户端（S1）
归属：`Packages/SSHMonKit/Sources/SSHMonCore/Connection/**`、`Packages/SSHMonKit/Sources/**/Testing/FakeConnectionService*`、`App/Shared/InProcess/**` 及 SSHMonKit 测试。
1. 无材料业务请求；provider 事件流登记；定向提示处理与供材条件（§4）；静默与交互分离；`authResult` → 记住密码（存储版本 vs 认证修订，§6）。
2. 删除 AirTTYAuthGrant / Lease / 退役窗口 / leader-waiter / K2/K4/K6 授权部分；保留 SFTP 就绪等待、取消、epoch、禁止重放。
验收：SSHMonKit 全部测试、golden 与 Go 一致。

## D5 · Swift macOS + iOS（S2 + S3）与全量门禁
归属：`Packages/SSHMonKit/Sources/SSHMonSSHMac/**`、`App/macOS/**`、`App/iOS/**`、`App/Tests/**`。
1. macOS：稳定认证修订跨重启；手动跳板 A→B 按修订读取；ssh_config 手输覆盖；证书替换；编辑不杀旧会话；主动断开作废全部旧键；provider 实现（Keychain / SE / 文件 / agent）。
2. iOS：清单可信判定（悬空跳板、Keychain 字段缺失 → 不可信且零 GC）、并发发布；旧 PEM 迁移；私钥目标一次性密码覆盖跨端；provider 实现；真实 cbridge 认证与跨重启修订。
3. 产品门与安全回归门（契约 §11），`./scripts/test-all.sh --track direct` 与 `--track mas` 无标记 PASS。
