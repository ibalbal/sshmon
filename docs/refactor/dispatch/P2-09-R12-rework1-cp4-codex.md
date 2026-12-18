# P2-09 返工 1 · 检查点 4（Codex，先 Go 后 Swift，串行）

沿用 `dispatch/P2-09-R12-rework1-cp3-codex-common.md` 的全部规则（工作区、不提交、只做本卡、不改系统网络配置、不上传、磁盘紧张复用 .build、行为级 RED→GREEN、禁止 sleep 判定未发生）。依据：返工卡 `dispatch/P2-09-R12-rework1.md`「检查点 4」「共同要求」「验收」；主代理裁定见 `cards/P2-09-R12.result.md` 末尾各节。不要通读全部历史报告，按需查。

## Go 部分（只写 mesh/**、scripts/e2e/**，报告 `docs/refactor/phase-2-evidence/p2-09-r12-rw1-R1W-cp4.md`）
1. **删除审计（Go）**：确认已不存在：以裸 identity 借用的业务入口、`OnCommit` 先于建 entry 的顺序、`targetConstraint`、`sentFactors()` 身份、HTTP 处理器内分散的信任修订推进；报告列出全部本轮删除符号（汇总 cp1–cp4）。
2. **P1-9**：`TestP209R1WaiterRevalidatesGrantAfterWake`、`TestP209R1RevokeAfterLeaseBeforeChannel`；修正 `connsvc/p2_09_r1_redo_grant_more_test.go:185–203`（失去传输的 Handle 不得签票）；双实例双传输交叉借用、单条断开、跳板交叉借用用例；**核实 `sshcore/portforward.go` SyncForwards 以身份相等保留旧 route 的问题**（双实例同身份不同传输代次时转发是否沿用非本次租约），有缺陷则行为 RED→GREEN 修复。
3. **真实 sshd**：`TestP209R1RealSSHDIdentityAndGrant`，命令 `AIRTTY_P209_REQUIRE_REAL_SSHD=1 go test -count=1 -v -timeout 10m -run '^TestP209R1RealSSHDIdentityAndGrant$' ./connsvc`，无跳过，覆盖真实认证、原身份复用、撤权、跨 ServerID 隔离；完整输出写 `docs/refactor/phase-2-evidence/p2-09-r1-redo-real-sshd.log`。
4. **确定性**：把 `connsvc/p2_09_reconnect_test.go:95,132,211,220`、`sshcore/forward_reconnect_test.go:194,205,216,264` 的定时等待换成 barrier / 计数 / 完成事件 / 可控时钟（`TestP209PasswordAReconnectScenario` 在全量门禁负载下偶发失败于 :92）。
5. 自查：`go vet ./...`；`go test -race -count=1 ./...`；`scripts/check-go-file-size.sh`；`scripts/e2e/selftest.sh`。

## Swift 部分（Go 完成后再做；只写 App/**、Packages/SSHMonKit/**，报告 `docs/refactor/phase-2-evidence/p2-09-r12-rw1-R2W-cp4.md`）
1. **删除审计（Swift）**：确认已不存在：Lease 带材料 `mode`、SFTP 首字节激活、`.policyDenied` 重认证、R2「`credentials:`」旧调用；报告列出本轮全部删除符号。
2. **P1-8 macOS 执行级测试**：生成密钥、Secure Enclave、忘记 / 手动写入跳板凭据、导入密钥文件之后旧授权失效——为这些写入点提供可注入存储（统一入口，不加测试专用分支），写执行级测试。
3. **MAS 稳定失败**：`MacOSOptimizationRegressionTests.testDaemonStderrWritesOver64KBWithoutPipeDeadlockAndReadsFailureDiagnosticFromOffset` 在 MAS 轨道稳定失败（`netd.log` 不存在；MAS 版不拉起外部 netd）。按轨道语义修正（外部 netd 专属行为的测试只在 direct 轨道编译 / 运行），不得用跳过掩盖 direct 轨道行为。
4. **C.1 核对**：确认共同要求 C.1 的断言已由真实生产入口的测试覆盖（提示期间授权入口 3、leader 1、waiter 2、材料读取 1、新认证 ticket 1、认证尝试 1；完成后成功认证 1、Handle 借用 2、额外读取 0、额外认证 0；QuickConnect netd 重启后恰好再问一次；已保存来源 epoch 变化后重新读取认证且后续零重复读取；取消结束同轮等待者；无后台交互权限进入等待授权），缺的补上。
5. 自查：`bash scripts/check-apple-standards.sh`；`swift test --package-path Packages/SSHMonKit`；iOS runner（`AIRTTY_R2_PRODUCTS=$PWD/.build/rw1-r2w-dd/Build/Products/Debug-iphonesimulator`，先构建）；macOS 测试目标定向运行；`scripts/check-unwired-hooks.sh`。

完成各自部分后写报告并停止；主代理随后跑 direct + mas 全量门禁与 Codex 正式复审。
