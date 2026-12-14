你是 Codex（本次作为执行方，agy 正在另一 worktree 做 P2-09 且周额度紧张），在 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1b` 完成 **P2-02b-1b-i 收尾（Core 侧）**。只改 `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/**` 与 `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/**`（必要时 `Testing/FakeTerminalPTYTransport.swift`）；不改 `Connection/**`、`App/**`、SwiftTerm、契约；不 commit、不 push；构建目录 `.build/p2-02b1b*`。Q1/Q2 不在本次范围。

依据：你的复审 `/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-02b1b-i-r1review-codex.last.md`（B1、B2、B5、B8 未闭合 + 第 2 节新增问题）。Claude 裁定如下，按此实现：

1. **满环与失效不得静默**（B1 / P0）：写入环满拒绝 → 一次 `inputNotice = .queueFull(bytes:)`，且该笔不向插件报告 `.userInput`；失效清理（换代、Q44、失权）丢弃的待写 → 一次 `.discarded(bytes:)`（同一次清理合并为一条）。调用方能区分「已入环 / 被拒」。超过环容量的单笔粘贴在已有阻塞写时按 `.queueFull` 拒绝并提示，不拆半写入。解析队列上捕获输入的闭包积压同样计入该上限，不得另成无界队列。
2. **回放提示改用「基线」而非逐行掩蔽**（B2 / P0，取代 `LiveFilteredScreenReader` 方案，删除它）：状态与通知分开。插件始终读完整屏幕，活动状态（如「等待审批」「配额用尽」）可以反映回放画面——这是当前真实状态，不是副作用。**外部副作用**（通知、声音、`TerminalHints` 触发的一次性提示）只在提示**首次出现于实时阶段**时触发：在回放 / 合成段结束、首个实时段解析前，记录当前屏幕上已识别提示的指纹集合（种类 + 规范化文本）作为基线；实时阶段识别到的提示若指纹在基线中则不触发；提示从屏幕消失即从基线移除（之后再出现视为新提示）。覆盖：同行无关字符更新不触发、跨边界补全的审批菜单（`1. Yes` + 实时 `2. No`）触发一次、活动插件不产生通知、迟滞到期不触发。
3. **终态不得提前抑制前序副作用**（P1）：输入门与副作用门分开。读到 `.ended` 只关输入门；副作用门在 `.ended` 的有序解析屏障处才关闭，前序实时输出的 BEL / 通知 / 剪贴板照常触发。`detach()` 仍按既有规则立即关闭两者。
4. **控制事件按实际成本计入 L3 预算**（B5）：生产路径为每个屏障传入真实编码成本（复用 `AirTTYStreamFrame` 已有成本计算的口径，不在 Terminal 层复制实现；若无法在不改 Connection 的前提下取得，按载荷 JSON 编码字节计），与输出字节共用预算。
5. **一次性反馈有界且不丢语义**（B8）：反馈按种类合并而非丢最早项——`.discarded` / `.queueFull` 累加字节与次数，`.denied` 保留最近原因与计数，关闭裁定单独保留；主线程投递每帧至多一次（合并调度），不再每事件一个 `main.async`。关闭被拒不直接改可观察状态，走同一反馈通道。
6. **协议错误分离**（P1）：公开 `detach()` 若遇到进行中的协议错误释放，等待其 `transport.detach()` 完成再返回；终态发布不早于释放完成。

每条先写修复前会失败的确定性测试（保留 RED 日志），再改；结果逐条列「修复前失败 → 修复 → 测试名」。验收：SSHMonKit 全量 + Terminal/Connection 相关 TSan、`./scripts/check-unwired-hooks.sh`、`./scripts/test-all.sh`（direct）PASS。结果追加 worktree `docs/refactor/cards/P2-02.result.md`「2b-1b-i 收尾（Core 侧）」，证据 `docs/refactor/phase-2-evidence/p2-02b1b-i-r2-*`。每个 Swift 文件 ≤ 500 行；不轮询、不 sleep、不 `try?` 吞决定结局的错误。
