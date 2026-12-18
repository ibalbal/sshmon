# P2-09 R3/R4 重新规划 · 对照（Codex，只读）

R3、R4 卡按旧方案（跨进程 AuthGrant）写成：`/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-09-R3-agy.md`、`P2-09-R4-agy.md`。现已改为契约 v2（`cards/P2-09-pull-contract.md`），R1+R2 已在 worktree `/Users/y/data/ios/sshmon-wt/p2-09` 分支 `refactor/p2-09`（f635043f）完成并 APPROVE，报告在 worktree `docs/refactor/phase-2-evidence/p2-09-pull-*.md`。

请逐条对照 R3 §5.1–5.6、§6、§8 和 R4 §5.1–5.6、T1–T8、§8（R11 白名单与金丝雀）、§9 删除清单、§10 平台专项，给每条一个判定：
- **已完成**：给实现位置或测试名（文件:行 / 测试名，一处即可）。
- **不再适用**：契约 v2 下该概念已删除（说明一句原因）。
- **仍需做**：说明还缺什么、估计规模（小 / 中 / 大）、属于 Go / Swift / 真机。

最后给出建议：剩余项合并成一张收尾卡的范围（目标、文件归属、验收命令），以及哪些只能真机做（硬件 SE、iOS 真机、真实 OpenSSH ProxyJump 别名等）。

只读；不运行 git、不读 `.git`、不改文件。省额度（用户要求）：用 `rg -n` 核对，不通读大文件，不跑测试；输出用表格，总长 2 页内，中文。
