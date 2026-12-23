# 小卡：门禁测试基础设施（Codex 实现，agy 无额度期间）

先读 `docs/refactor/cards/AGY-CODE-RULES.md`，代码要求同样适用。
- 工作区：`/Users/y/data/ios/sshmon-wt/p2-test-infra`（独立 worktree）。
- 不要运行 git，不要读 `.git`，不要读凭据文件。
- 只做下面两项。

## 1. 修复 `RenderTestAsyncSignal.wait` 偶发崩溃（门禁偶发 FAIL 的根因之一）
**证据**：`~/Library/Logs/DiagnosticReports/` 下有 3 份 xctest 崩溃报告（12-22 19:08、19:19，12-23 06:08），栈顶都是 `_dispatch_queue_xref_dispose.cold.1` ← `-[OS_dispatch_source _xref_dispose]` ← `RenderTestAsyncSignal.wait(timeout:until:)`。
**根因**：`Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRenderIntegrationHost.swift` 里的 `wait` 先创建 `DispatchSource` 计时器（这时还是 inactive 状态），然后：
- 如果在锁内 `predicate()` 已经为真，就走 `guard let id = waiterID else { timer.cancel() ... }`。这个源从未被激活，就被取消并释放了，libdispatch 判定为「释放 inactive 对象」，直接 trap。
- 另外，`signal()` 可能在 `timer.resume()` 之前就取消掉这个计时器。

**要求（结构性）**：只有真正需要等待时才创建计时器；创建后，要在任何可能的 `cancel` 之前完成 schedule、设置 handler 并激活。可以先在锁内分配 id 并登记 waiter，登记前把计时器准备好并激活。目标是任何路径上都不会出现「inactive 源被 cancel 或释放」的情况。
- 同文件另一个用 `DispatchSource` 的等待工具（文件开头约 18–37 行的 `wait(duration:)`）也按同一规则检查一遍。
- 补一条压力测试：在 `predicate` 已经为真、以及 `signal()` 与 `wait` 并发的情况下循环 10,000 次，不能崩溃。
- 验证：`swift test --package-path Packages/SwiftTerm --filter 'RenderTestAsyncSignal|TerminalRenderIntegration'` 连跑 3 次，全部通过。输出写到 `.build/infra-swiftterm-*.log`。

## 2. `test-all.sh` 只保留最近 10 次运行产物
现在 `.build/test-all/<时间戳>-<pid>/` 会无限累积，约 52 次运行占了 10 GB。
**要求**：
- 每次运行**开始时**，删除 `.build/test-all/` 下除最新 10 个以外的旧运行目录。
- 只删格式为 `YYYYMMDD-HHMMSS-PID` 的目录，不碰 `latest` 链接，也不碰其他文件。
- 不删除仍在运行的目录：目录名里的 PID 对应的进程还活着，就跳过。
- 保留个数用环境变量 `TEST_ALL_KEEP_RUNS` 配置，默认 10。
- 实现放在 `scripts/lib/` 下的独立小函数或脚本里，`test-all.sh` 只负责调用。
- 验证：用一个临时目录构造 15 个假运行目录（其中 1 个带当前 shell 的 PID）加上 `latest` 链接，运行清理逻辑后应剩下：最新 10 个、带活 PID 的那个、`latest`。把测试写成可重复执行的脚本测试，放在 `scripts/` 现有测试旁边。

## 交付
用不超过 10 行列出：改了哪些文件、删了哪些符号、验证命令和结果。
