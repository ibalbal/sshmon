# P2-09 R1+R2 返工 1 · 正式复审（Codex，只读）

你在 2026-12-15 首次审查（`docs/refactor/dispatch/P2-09-R12-review-codex.last.md`）给出 REJECT：6 项 P0、9 项 P1。返工 1（唯一一轮）已完成，请复审**本轮差异**，给出最终结论：APPROVE / REJECT（逐项）。只读：不要修改任何文件，不要运行会写工作区的命令（可以读文件、`git diff`、`git status`；如需运行测试，只用不写工作区源码的定向 `go test`，Go 须用 `scripts/lib/go-toolchain.sh` 选出的 1.25）。不要读 `.git` 目录内部文件。

## 范围与依据
- 工作区：`/Users/y/data/ios/sshmon-wt/p2-09`（全部改动未提交；返工前无独立快照，请以你首次审查列出的文件:行为线索核对是否闭合）。
- 接口：`/Users/y/data/ios/sshmon/docs/refactor/cards/P2-11-interface.md` 的 B.21（K1–K10，冻结）。
- 返工卡：`/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-09-R12-rework1.md`。
- 主代理验收记录与裁定：`/Users/y/data/ios/sshmon/docs/refactor/cards/P2-09-R12.result.md` 末尾「返工 1 …」各节（含逐项闭合表与已知边界）。
- 各检查点报告（worktree `docs/refactor/phase-2-evidence/`）：`p2-09-r12-rw1-R1W-{k1-wire,cp1,cp2,k24-types,cp3,cp4}.md`、`p2-09-r12-rw1-R2W-{cp1a,cp1,cp2,cp3,cp4}.md`。按需查阅，不必通读。

## 请回答
1. 首次审查 P0-1…P0-6、P1-1…P1-9 及 C.1 逐项：已闭合 / 未闭合（给文件:行与触发场景）。
2. 本轮新引入的 P0 / P1 级缺陷（重点：授权绑定传输代次与恢复、撤权原子性、K4 发布点与客户端激活、SFTP 等待、K6 重试、K7 记住密码依据、K9 退役窗口、iOS 清单状态机、跨端 wire 一致性）。
3. 主代理裁定是否有你不同意的（FIDO2 判定时机、Recover 恒不确认密码、主机密钥替换后托管 PTY 以 policyDenied 结束、K9-9 迁移不撤销授权、悬空跳板引用不入可信判定）。
4. 已知边界是否可接受：macOS 四类新场景无独立改前 RED；iOS 业务服务部分用 Fake（另有真实 cbridge 定向）；Secure Enclave 用软件 P-256 provider。
5. 结论：APPROVE（可进入 R3/R4）或 REJECT（列出必须修复项，P2 以下请标为可入 BACKLOG）。

用中文，结论放最前。
