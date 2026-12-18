# P2-09 返工 1 · 检查点 3 起改由 Codex 实现（用户 2026-12-16 指定）

你接手 AirTTY 重构 P2-09 R1+R2「返工 1」的实现。此前检查点 0–2 由 Claude 子代理完成并经主代理（Claude）验收；检查点 3 进行到一半时 Claude 额度用尽，用户指定由你接手。所有说明、报告用中文。

## 工作区与硬性规则
- 工作区：`/Users/y/data/ios/sshmon-wt/p2-09`（分支 refactor/p1-03 的 worktree）。约 530 个未提交改动是本轮及之前已验收的成果：**在其上继续，不得回退、stash、checkout、reset，不要提交、不要 push**。不要读 `.git` 目录内部文件，基线用 git 命令（`git diff` / `git status`）确认。
- 项目规则：`/Users/y/data/ios/sshmon/AGENTS.md`。尤其：只做本卡范围；不打补丁（新建统一实现 → 迁移全部调用方 → 删除旧实现）；零假按钮；**绝不修改系统网络配置**（route、networksetup -set*、pfctl、DNS、系统代理、防火墙等）；不上传任何内容到云端或外部服务；不 `go get` 新依赖。
- 同一工作区里有另一个 Codex 进程并行实现另一端（Go / Swift 各一），目录归属见你的分卡，**不得修改对方目录**。共享契约（wire / golden）以 Go 侧交接文件与 `mesh/conn/WIRE.md` 为准；发现 B.21 或交接文件无法表达、或两端冲突时，停下并在报告中说明，不要自行改协议。
- 不要运行全量 `./scripts/test-all.sh`（主代理负责总门禁），只跑定向命令。Go 必须用 1.25：在 bash 中 `cd /Users/y/data/ios/sshmon-wt/p2-09 && source scripts/lib/go-toolchain.sh && sshmon_use_go_toolchain "$PWD"`（不要用全局 go 1.24）。
- **磁盘只剩约 5 GB**：复用已有构建目录（Go：`.build/gocache` 由工具链脚本设定时自动使用；Swift：`.build/rw1-r2w-dd`（iOS）、`.build/rw1-r2w-mac-dd`（macOS）、`.build/rw1-r2w-mas-dd`（MAS）、SwiftPM 默认 `.build`），不要新建 derivedData 或复制整棵源码树。
- 测试纪律：每项行为级 RED → GREEN（不接受编译期 RED；原实现已正确的标 BASELINE GREEN）；并发 / 时序用 barrier、调用计数、完成事件或可控时钟，**不得用 sleep 判定「没有发生」**。RED/GREEN 日志放 `docs/refactor/phase-2-evidence/` 下你分卡指定的前缀。

## 依据（必读）
1. 返工卡：`/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-09-R12-rework1.md`（「检查点 3」与「共同要求」）。
2. 接口：`/Users/y/data/ios/sshmon/docs/refactor/cards/P2-11-interface.md` 的 **B.21（K1–K10，冻结）**；与 B.11–B.19 冲突时以 B.21 为准。
3. Codex 首次审查原文：`/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-09-R12-review-codex.last.md`（各 P0/P1 的文件:行与触发场景）。
4. 主代理验收记录与裁定：`/Users/y/data/ios/sshmon/docs/refactor/cards/P2-09-R12.result.md` 末尾「返工 1 · 检查点 …」各节（**其中裁定必须遵守**）。
5. 已完成检查点的子代理报告（worktree `docs/refactor/phase-2-evidence/`）：`p2-09-r12-rw1-R1W-{k1-wire,cp1,cp2,k24-types}.md`、`p2-09-r12-rw1-R2W-{cp1a,cp1,cp2}.md`。

## 接手方式
先盘点：读上述报告与验收记录，再用 `git diff` / 读文件确认检查点 3 已写到哪里（下方分卡列出了中断时的已知进度），只完成未完成部分；不要重写已验收的检查点 0–2 成果。

## 交付
完成检查点 3 本端全部项后，写分卡指定的报告文件：改了哪些文件（逐个）、新增 / 删除符号、每条通过条件对应的测试名、RED/GREEN 日志路径与完整命令、未完成项、「待登记 BACKLOG」（范围外问题，不要动手）。然后停止，不要进入检查点 4。最终回复给出报告路径与简短摘要。
