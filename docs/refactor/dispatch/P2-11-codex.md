你是 Codex，执行 AirTTY 重构任务 **P2-11：控制面协议版本与能力握手**。

先读，按顺序：
1. `AGENTS.md`（规则、门禁命令）、`docs/refactor/PLAN.md` §0.1 与 §1。
2. 接口契约 `docs/refactor/cards/P2-11-interface.md` **A 部分**（已冻结；B 部分属于 P2-09，本卡不做）。
3. 任务卡 `docs/refactor/cards/P2-11.md`——以它为准，包括两个阶段、文件范围、不做、验收、证据。

**执行方说明**
- HEAD 为本卡的派发提交。不要 commit。
- 只改任务卡「文件范围」列出的文件；不得修改契约文件、`SSHMonCore/Terminal/**`、`Packages/SwiftTerm/**`、Windows 客户端；不修改系统网络配置。契约有疑问写进 `cards/P2-11.progress.md` 的「质询」，按最合理且不违背契约的方式继续。
- 不打补丁：新握手是唯一实现；删除按字段存在推断版本的分支与 CLI 的第二个请求构造器，结果中逐个列出删除的符号。
- 构建目录用 `.build/p2-11*`。真实 socket、`go test -race`、`./scripts/test-all.sh` 需要在沙箱外运行。
- 不得轮询、不得用 sleep 等待、不得用 `try?` 或 `_ =` 吞掉决定结局的错误；不新增依赖。
- 阶段一完成并自测通过后，在 progress 记录，再做阶段二。两阶段都完成才写 result。
- 全量验收：`./scripts/test-all.sh`，结果文件写 summary 路径与结论；不要设置夹具环境变量。

**交付**：`cards/P2-11.result.md`（做了什么、删了什么、两阶段测试输出摘要、App 机械修改清单、改动文件清单、未完成项）与 `phase-2-evidence/p2-11-*`。
