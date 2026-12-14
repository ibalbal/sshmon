你是 Codex，**只读审查，不改任何文件**，中文回答。审查 **P2-09 连接目标与凭据拆分** 的交付（安全相关卡），代码在 worktree `/Users/y/data/ios/sshmon-wt/p2-09`（未提交改动；新文件为 untracked）。

依据：执行卡 `docs/refactor/cards/P2-09.md`；唯一接口依据 `docs/refactor/cards/P2-11-interface.md` B 部分（冻结）；worktree 内 `docs/refactor/cards/P2-09.progress.md`（第 0 步核对）、`P2-09.result.md`、证据 `docs/refactor/phase-2-evidence/p2-09-*`。

只回答：
1. **安全阻断**：原始凭据（口令、私钥 PEM、私钥口令、证书，含每一跳）是否仍可能进入可返回、可记录、可长期持有的结构或日志 / 错误 / SSE / 诊断 / golden；一次性容器的全部释放点是否覆盖成功、失败、取消、超时；临时身份文件是否在 master 认证成功或失败后立即删除；`MarshalJSON` 等防线是否真实生效。逐条 文件:行 + 触发场景 + 改法。
2. **行为不变阻断**：认证、选路、FIDO2 / GSSAPI / OpenSSH 回退、Q47 连接复用、端口转发缺材料时 `authRequired` 停止重试、后台重连走现有认证提示（不新增重连循环、不重复提示，用户每主机只认证一次）是否被破坏。
3. **测试真实性**：金丝雀扫描是否真的经过真实认证入口并覆盖全部响应 / 事件 / 日志；正向对照是否证明扫描能检出；有无「测试为通过而改」。
4. **删除完整性**：卡中旧路径是否全部删除，无新旧并存或兼容分支。
5. **质询裁定建议**：`POST /v1/conn/cwd`——契约 B.3 列出可带 `credentials`，但已合入 `CWDRequest` 只有 `{sessionId}` 且只探测已有连接池不发起新认证。agy 保持 `{sessionId}`、拒绝 `credentials`。请给出建议裁定（改契约文本对齐现状，还是按契约实现），说明理由。
6. 裁定 **PASS（可合入）** 或 **REJECT（附唯一一轮返工的精确修改清单）**。非阻断意见单列，进 BACKLOG。
