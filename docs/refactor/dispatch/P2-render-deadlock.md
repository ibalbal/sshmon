# 渲染授权锁 ABBA 死锁（P1，App 偶发假死）· Codex 实现

先读 `docs/refactor/cards/AGY-CODE-RULES.md`，规则同样适用。
- 工作区：`/Users/y/data/ios/sshmon-wt/p2-render-deadlock`
- 不要运行 git，不要读 `.git`，不要读凭据文件。

## 证据
2026-12-23 主线门禁跑 macOS App 测试时，测试宿主卡死 48 分钟，停在 `TerminalArchitectureUpgradeTests.testWaitingApprovalFirstClassStateNotificationsAndExactPaneFocusRouting`。
完整线程栈：`docs/refactor/phase-2-evidence/render-deadlock/deadlock-20261223-0824.sample.txt`。

## 环
1. **渲染线程** `com.airtty.render.*`
   - 调用链：`TerminalRenderSurface.submitResolvedScene` → `TerminalMetalRenderer.submit` → `scene.commitIfAuthorized` → `TerminalRenderAccess.commit`。
   - 在 `storage.withLockUnchecked` 内执行 handoff。handoff 里调用 `drawable.addPresentedHandler`（`TerminalMetalRenderer.swift:342`），需要拿 **CAMetalLayer 内部锁**。
2. **CA 回调线程**
   - 已持有 CAMetalLayer 锁，回调 presented handler → `TerminalRenderSurface.handleGPUPresented` → `TerminalSurfaceMailbox.handleGPUPresented`。
   - 拿到**邮箱锁**后，调用 `TerminalRenderAccessTicket.isCurrent` → `TerminalRenderAccess.snapshot`，需要拿**渲染授权锁**。
3. **主线程**：`SemanticCommandGutterView.refresh` → `TerminalSurfaceMailbox.latestPresentedSnapshot`，等待邮箱锁。

渲染线程等 CA 锁，CA 线程等渲染授权锁，形成环；主线程又等邮箱锁，于是整个 App 冻结。
`TerminalRenderAccessTicket.commit` 的注释写明「handoff 中不得有客户端回调」，但这里实际调用了会和回调线程互锁的框架 API。

## 要求（结构性，不要只挪一行）
- **读取渲染授权不得等待提交时持有的那把锁。** 把 `Snapshot`（mode / generation / paused）发布为原子值（例如 `Synchronization.Atomic` 打包，或等价的无锁发布），`snapshot`、`isCurrent`、`isVisible` 只读这个原子值。
- `commit` 与 suspend / revoke / pause 之间仍然串行，保持现有语义：revoke 返回后，不会再有新的 commit 生效。
- 观察者通知不得在锁内回调，现在已经是这样，保持即可。
- 审一遍 SwiftTerm 渲染路径（`Apple/Rendering/**`、`Apple/Metal/**`、`Concurrency/TerminalRenderAccess.swift`、`TerminalSurfaceMailbox`）中所有 `withLock` / `withLockUnchecked` 的锁体，找出在我们自己的锁内调用 Metal / QuartzCore API、或调用可能回到我们代码的回调的地方，在报告中逐处列出并给出处理结论。
- 如果你认为另一种做法更简单、更正确（例如把 `addPresentedHandler` 移出 handoff），可以采用，但必须说明为什么它能消除整类问题，而不只是这一处。

## 测试（确定性，先 RED 后 GREEN）
- 在 handoff 内，启动另一个线程读取 `ticket.isCurrent`，并带超时等待它返回。修复前必然超时（复现死锁），修复后立即返回。
- 并发 revoke 与 commit 压力测试：revoke 返回之后，不得再有 handoff 被执行。

## 验收
- 运行 `swift test --package-path Packages/SwiftTerm`。沙箱里没有 Metal 时，在报告中说明哪些用例被跳过。双轨门禁由 Claude 在亮屏环境下跑。
- 写 `docs/refactor/cards/P2-render-deadlock.result.md`：根因、改了哪些文件、删除了哪些符号、锁体审计清单、测试结果。

节省额度：用 grep 定位，不要通读整个仓库。
