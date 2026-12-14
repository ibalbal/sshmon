你是 Codex，**只读审查，不改任何文件**，中文回答。限定范围复审 **P2-09 返工 1**（worktree `/Users/y/data/ios/sshmon-wt/p2-09`，未提交改动）。

依据：你的审查 `docs/refactor/dispatch/P2-09-review-codex.last.md`（S1–S8、B1–B6、R1–R12）；返工卡 `dispatch/P2-09-r1-agy.md`；契约 `cards/P2-11-interface.md` B.9；worktree 内 `docs/refactor/cards/P2-09.result.md`「返工 1」与证据 `phase-2-evidence/p2-09-r1-*`。

只回答：
1. R1–R12 逐条「闭合 / 未闭合（文件:行 + 场景）」；修复前失败测试是否真实；R11 是否已删除 SSE 豁免、扫描是否覆盖真实输出且有正向对照；R9 改前改后行为对照是否可信。
2. 本轮是否引入新的安全、正确性、并发问题（尤其「用户每主机只认证一次」、不新增重连循环、取消不启动 shell）。
3. **质询评估**（result「返工 1 · 五、质询」）：托管 SSHCore PTY 断线时，若材料只在平台（Keychain 内联私钥 / 证书、外部密钥证书），池与 agent 都未命中，当前 fail-closed 进 `authRequired`。Claude 拟裁定：新增 `PromptKind = credentialRequired`（不含任何秘密，只含目标 / 跳的身份元数据与 `keyRef`），有附着方时由平台凭据来源**无交互**自动应答，经 `POST /v1/conn/prompts/{id}` 回传 `DialCredentials`（纳入 B.3「可带 credentials」与 B.4 一次性容器与释放点）；需要用户输入时才走现有口令提示；无附着方仍 `authRequired`。请评估是否正确、是否有更好的方案、安全风险与必须的测试，并判断这是否阻断本卡合入（还是另开小卡）。
4. 裁定 **PASS（可合入）** 或 **REJECT**（只列正确性 / 安全阻断）。非阻断单列。
