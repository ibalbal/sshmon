P2-09 返工 1（唯一一轮）。依据：Codex 安全审查 `/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-09-review-codex.last.md`，裁定 REJECT；Claude 接口裁定见 `docs/refactor/cards/P2-11-interface.md` 新增 **B.9**（主工作区；`cwd` 维持现状并改契约文本、`externalSign` 结构化签名请求、`inlineIdentity.publicKey`、客户端发送门禁）。

**必须完成**：审查第 6 节 R1–R11 全部，R12 按 B.9 落实。例外：S8 第 2 点（hello 与请求之间控制实例被替换）不做，已记 BACKLOG；S8 第 1 点照做。
- 每条先写在修复前会失败的确定性测试，再改；结果逐条列「修复前失败证据 → 修复 → 测试名」。
- R11：删除测试中对 SSE 的豁免（`p2_09_acceptance_test.go:1069–1089` 一类），按结构白名单扫描真实输出；在认证结束且连接仍存活时检查长期持有者；补真实编码的正向对照与中断测试。
- 行为不变（R6–R9）：目标与每一跳的 Q47 复用、FIDO2、agent 匹配、GSSAPI、显式密钥优先级与改前逐项对照，给对照表。用户每主机只认证一次（硬规矩），取消不启动 shell。
- 顺带：`p2_09_acceptance_test.go` 按金丝雀 / 释放点 / 重连 / 身份复用拆分，每个文件按仓库规定行数上限。

验收：卡中全部验收命令（Go vet/test/race、Swift、unwired hooks、`./scripts/test-all.sh` direct PASS），重新生成三份专项证据与结果。结果追加到 worktree `docs/refactor/cards/P2-09.result.md` 新节「返工 1」，证据 `p2-09-r1-*`。若 B.9 仍不足以实现某项，写「质询」并停在该项。

约束：只在 worktree `/Users/y/data/ios/sshmon-wt/p2-09`；只用 Gemini 4 Neon (XHigh)；不要 monitor，最多 2 个子 agent（Go、Swift）；不 commit、不 push；遇弹窗或锁屏只记录不等待。
