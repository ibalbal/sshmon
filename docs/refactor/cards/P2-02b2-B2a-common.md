# P2-02b-2 B2a · 两张子卡共同规则（agy，2026-12-21 起）

- 工作区 `/Users/y/data/ios/sshmon-wt/p2-02b2`（分支 `refactor/p2-02b2`，B1 已提交）。**不要读 `.git`、不要运行 git、不要 commit**；Claude 负责提交。
- **只执行你自己那张子卡**；不拆卡、不开 `/swarm`、不启动子代理。两张子卡由两个 agy 进程同时执行，文件归属见各卡「只能修改」，**列表外文件一律只读**；需要改列表外文件时停下，在报告里写明原因。
- 规格原文：主仓库 `docs/refactor/dispatch/P2-02b2-agy.md`（§4 进度、§6 搜索、§12.1、§13 R2/R5）。卡与原文冲突以卡为准。
- 不打补丁：新统一实现 → 迁移全部调用方 → 删除旧实现；禁止为单一场景加豁免 / 标志、在调用点而非所有者处修复、新旧并存、`try?` / 空 catch 吞错、为测试开特例。Claude 会逐段读 diff，出现即退回。
- 零假按钮；不改 App 页面；绝不修改系统网络配置；不上传云端。
- 先 RED 后 GREEN：新增用例先在当前代码上失败（记录输出），再实现。
- 段末验证：定向 `swift test --filter` + 同过滤器 `--sanitize=thread` 一次；SwiftTerm 改动另跑 SwiftTerm 定向。**不要跑 `./scripts/test-all.sh`**（Claude 跑）。
- 交付：1 页报告写到 worktree `docs/refactor/phase-2-evidence/p2-02b2-B2a-<P|S>.md`：改动文件清单、删除符号 + `rg` 零命中命令、测试命令与结果摘要、未完成项。写完即停。
