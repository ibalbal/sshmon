你是 Codex，**只读审查，不改任何文件**，中文回答。首次审查 **P2-09 R1（Go）+ R2（Swift / iOS）统一认证身份重做**，worktree `/Users/y/data/ios/sshmon-wt/p2-09`，全部为未提交改动（大量新文件未跟踪：用 `git -C /Users/y/data/ios/sshmon-wt/p2-09 status --short` 与 `git ls-files --others --exclude-standard` 列全，不要只看 `git diff`；不要读 `.git` 目录内部文件）。

依据（按优先级）：
1. 契约：主仓库 `docs/refactor/cards/P2-11-interface.md` 中「P2-09 统一认证身份修订」B.11–B.17，及 B.18（R1 质询裁定）、B.19（R2 质询裁定）。
2. 任务卡：主仓库 `docs/refactor/dispatch/P2-09-R12-agy.md`。
3. 结果文件：主仓库 `docs/refactor/cards/P2-09-R12.result.md`（含第 1–5 次总门禁与修复记录）。
4. 证据：worktree `docs/refactor/phase-2-evidence/p2-09-r1-redo-*`、`p2-09-r2-redo-*`、`p2-09-r12-*`；golden 交接 `p2-09-r1-redo-golden-handoff.md`；设计偏差 `p2-09-r1-redo-design.md` 第 7 节；验收门禁 worktree `.build/test-all/20261215-102205-98215/summary.txt`（PASS）。

用户裁定（硬约束）：采用 AuthIdentity / AuthGrant / AuthAttempt；ServerID 是隔离边界；同一账号 + 同一客户端实例 + 同一主机认证身份在 SSH 传输存活期间只认证一次；无法证明身份的 OpenSSH 允许每次操作认证（Q47/Q49 例外）。审查标准是「最佳设计」而不是「功能做完」：找补丁式实现、新旧并存、重复推导、隐式全局依赖、可维护性问题，同时考虑用户体验（不重复打扰、状态清晰、无意外）。

请重点审查：
A. R1 Go 认证核心：AuthIdentity 唯一构造、AuthAttempt 签名门控、AuthGrant 注册表（Pending→Active→Revoked/Void、证明只存 HMAC 摘要）、`/v1/conn/auth/revoke`、Pool.Authenticate/Borrow/Recover、B.18 跳板前缀借用 / peer Offer 作废 / configVersion 撤权；删除清单是否真的删干净（结果文件列出的符号）。
B. R2 Swift：`AirTTYAuthGrantCoordinator`（leader / 排队 / 激活 / 放弃 / 借用失败重认证）、`AirTTYAuthorizer.run` 的发送闸门、`AirTTYCredentialBindingRegistry` 快照与退役、各凭据来源（Bound / QuickConnect / OneTimeOverride）的一次性语义、iOS `FleetCredentialVault` 修订事务；macOS / iOS 调用方是否都走同一授权入口。
C. 第 1–5 次门禁之间的修复（结果文件「5 项回归定位与修复」「总门禁第 2–5 次」「身份档案与注册表同步」各节）：
   1. 两处测试改写（`AirTTYNetdKillTests` 改用已保存密码来源；`AirTTYConcurrentAuthenticationScenario` 由「等三路 ticket」改为「提示期间最多 leader 一个 ticket」）是否掩盖了产品缺陷；「一次性密码 + netd 重启 → 再询问」作为设计行为是否成立。
   2. `AirTTYConnectionPresentation.stopObserving` 与测试辅助 `observeSharedPresentation`：接口是否合理；`SSHTerminalSession.connectionParameters()` 经 `AirTTYConnectionPresentation.shared.bindingRegistry` 隐式取注册表是否应改为注入（给出建议，是否进 BACKLOG）。
   3. 注册表端点单一来源修复（`SSHConnectionConfiguration.wireEndpoint`、`ServerIdentity.endpoint`、`JumpIdentity.username`、`matchesServer` 比较 `sshConfigAlias`、保留 HOST_SSH host/port 容忍）是否完整正确：有无其他路径仍在用原始字段推导身份；`serverIdentity` 以 `jumpChain: []` + `hasHops: jumpChannelID != nil` 投影是否与真实目标等价（跳板解析失败、peer、HOST_SSH、直连 peer、本机节点）。
   4. `AppModel` 身份档案载入后同步、`persistIdentities()` 重新同步：是否覆盖所有身份档案变更入口；身份档案非 username 字段（密钥、证书）变更不退役快照——是否必须在本卡修，还是按 B.19-2 归 R4。
D. 测试质量：RED→GREEN 是否真实（R2 的 RED 为编译期 RED，行为级由删除的旧断言佐证——请评估是否足够）；有无 sleep / 放宽超时之类规避；`usesSSHConfig: true`（默认）路径之外还有哪些默认配置路径没有被 R2 测试覆盖。

输出格式：
1. 裁定：**PASS（可合入工作区，继续 R3/R4）** 或 **REJECT**。
2. 阻断项（P0 / P1）：每条给 文件:行、触发场景、为什么是设计问题、建议的统一修法。
3. 非阻断项（会进 BACKLOG）：同样给位置与建议。
4. 对 C.1–C.4 的逐条结论。
