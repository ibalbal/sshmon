# P2-09-R34 · 契约 v2 收尾（Codex，用户 2026-12-17 批准）

卡片：`docs/refactor/cards/P2-09-R34.md`（只做其中「终点线」4 项；「不在本卡」各项**不要碰**）。对照依据：`docs/refactor/dispatch/P2-09-R34-replan-codex.last.md`（你上一轮的结论，可直接用其中的文件行号）。契约 v2 冻结：`docs/refactor/cards/P2-09-pull-contract.md`，不得修改契约与 wire。

工作区：主仓库 `/Users/y/data/ios/sshmon`（`refactor/p2-09` 已合入）。不运行 git、不读 `.git`；不跑 `test-all.sh`（主 agent 跑）；绝不修改系统网络配置。

## 省额度规则（用户要求，优先于其他习惯）
- 只读相关文件；`rg -n` 定位后按行号读片段，不通读大文件，不读日志全文。
- 不重复读已读文件；不把大段代码或输出贴回对话。
- 测试只跑定向用例（`-run` / `--filter` 精确匹配）；整包 `-race` 只在段末跑一次。
- 不做范围外的重构、改名、格式化；单文件不得超过 500 行（超了就拆）；报告 1 页。
- 两段串行：做完一段写报告并停止。

## 段 A · Go（第 2、3、4 项）→ 报告 `docs/refactor/phase-2-evidence/p2-09-R34-go.md` 后停止
2. **泄漏扫描补洞**：`p2_09_schema_test.go` 不跳过非字符串字段，递归检查嵌套对象 / 数组 / 自定义 `MarshalJSON` 输出；加负例（在嵌套字段放金丝雀必须失败）。金丝雀补：定向 provider 应答路径（应答后响应、事件、错误、诊断里无材料）、逐跳证书、OpenSSH master 路径（ControlPath、stderr 诊断、helper 环境）。
3. **真实 OpenSSH 专项**（本机隔离 sshd 夹具，缺 sshd/ssh 时测试**失败**而不是 SKIP；在门禁的必跑真实进程用例中登记）：`ssh_config` 别名 + ProxyJump 两跳；受管 master 下 PTY / SFTP / exec / 转发复用同一 master 且作废后全部终止；加密 PEM（口令经 provider）、证书；拨号中取消；旧代次输入被拒。复用已有夹具（`known_hosts_test.go`、`TestP209C1Item7RealOpenSSHControlMasterLifecycle`、`TestOpenSSHJumpPasswordMethodProof`），不要另造一套。
4. **删除完整性**：`masterFingerprint`、`ForwardIdentity`、`openSSHForwardIdentity` 等旧命名统一为「声明键」用语或删除（行为不变）；`business.go` 无秘密 `ConnectionRequest` 写明用途注释。报告里给 `rg -n` 零命中证明。
段末：`go vet ./...`、`go test -race -count=1 ./...`（mesh 下，Go 1.25：`source scripts/lib/go-toolchain.sh && sshmon_use_go_toolchain "$PWD"`），`scripts/e2e/selftest.sh`。

## 段 B · Swift（第 1 项）→ 报告 `docs/refactor/phase-2-evidence/p2-09-R34-swift.md` 后停止
1. **静默读取不弹任何系统交互**：
   - macOS：书签解析用 `.withoutUI`（及无挂载 UI 选项），`bookmarkDataIsStale == true` 时返回 `stale`，不自动续签、不弹窗；Keychain 静默读保持禁止交互。
   - iOS：Keychain 静默读用 `LAContext` 且 `interactionNotAllowed = true`；`errSecInteractionNotAllowed` / 需要用户在场时返回 `unavailable`，连接进入 `authRequired` 等待，不弹 Face ID。交互读（用户主动连接）行为不变。
   - 测试：注入式假 Keychain / 书签解析器验证选项与结果映射（stale→`stale`，interactionNotAllowed→`unavailable`），恢复路径只走静默读；不依赖真机。
段末：`swift test --disable-sandbox --package-path Packages/SSHMonKit --filter <相关>`，以及相关 macOS / iOS App 测试的定向 `xcodebuild test -only-testing`。真机（硬件 SE、Face ID、锁屏）归 P2-08，不做。
