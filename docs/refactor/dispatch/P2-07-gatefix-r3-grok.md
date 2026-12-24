# P2-07 门禁修复 · 第 3 轮（Grok 执行，小改）

**不要使用任何 MCP 工具、记忆工具、技能或子代理。**被拒绝的工具不要再试，直接继续。

先读 `/Users/y/data/ios/sshmon/docs/refactor/cards/AGY-CODE-RULES.md`。工作区：`/Users/y/data/ios/sshmon-wt/p2-07-wire`。不要运行 git，不要读 `.git`。所有命令都在前台运行。报告写完之前不要结束。

## 命令形式（任何一条命令被拒绝，整个运行就会结束）
- 全量测试：`./scripts/test-all.sh --only app,ios` 和 `./scripts/test-all.sh --only standards`
- 读文件和搜索：用 Read 工具，或单独执行 `grep` / `sed -n` / `cat` / `ls` / `find`（本机没有 `rg`）。不要用管道、`&&`、`;`、`cd`，不要在命令前加环境变量赋值。编辑用 Edit / Write 工具。

## 任务
Codex 审查发现，iOS 标签栏「更多」菜单里 `App/iOS/Terminal/TerminalTabStrip.swift:307` 的「回到最新输出」和「锁定历史滚屏」，在 iOS String Catalog 里没有条目，所以英文界面会显示中文。另外「回到最新输出」和三端统一的「回到最新」叫法不一致。
- 把「回到最新输出」改成复用已有的键「回到最新」。
- 在两端 String Catalog 中给「锁定历史滚屏」补上条目，英文为 "Lock Scrollback"；macOS 如果已有这个条目，就以 macOS 现有的英文为准。
- `grep -rn "回到最新输出" App` 确认产品代码里已没有这个写法。如果别处还有，一并改掉。
- 不要改动其他文件。

## 验证
上面两条全量测试都要通过。

## 报告
在 `docs/refactor/cards/P2-07-gatefix.result.md` 末尾追加「第 3 轮」一节，写明改动（标出文件:行）、两次运行的 summary 路径和结论。
