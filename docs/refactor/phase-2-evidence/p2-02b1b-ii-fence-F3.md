# P2-02b1b-ii · F3 SwiftTerm Q3 · 2026-12-18

**段内定向通过。** 仅 SwiftTerm，单代理。未运行 Git、全量门禁，未改 SSHMonKit、Kitty 按键、Q2、P2-04 调度或页面。

## 实现与文件（Packages/SwiftTerm，以下省略 .swift）

- Sources/SwiftTerm/Concurrency 下 TerminalStateGuard、TerminalRenderSource、新增 TerminalRenderAccess。guard 默认开放，暂停、授权、永久撤销共享单调代次。视口内再查，锁外物化后受保护交换帧。失效逐帧重置，优先于 DEC 2026。通知在访问状态锁外执行，不等待解析器。
- Sources/SwiftTerm/Apple/Rendering 下 Scheduling/{TerminalRenderSurface,TerminalRenderSurfaceTypes,TerminalRenderSurfaceMailbox,TerminalSessionIsolation,TerminalSurfaceSubmitter,新增 TerminalSurfaceRenderAccess}、Contracts/TerminalRenderSceneContracts。绑定失效同步撤销快照、历史记录读取及 layer，复用原会话门和解绑路径，渲染线程消费解绑时回收缓存。暂停时保留绑定意图，授权后重新绑定。
- 同目录 Metal/{TerminalMetalRenderer,TerminalMetalOffscreenCapture}。删除无条件交帧、截图交付、GPU 提交路径，无删除公开符号。场景携带原帧资格，回调注册及实际 commit 同处访问栅栏，锁外编码与回读，撤权不等 GPU。所有涉及 Swift 文件 ≤500 行。
- 新增 Tests/SwiftTermTests/TerminalRenderAccessTests。C01–08、C14–16 覆盖恢复安装、双入口和新入口、旧帧、视口内与锁外屏障、DEC、readContent、staged resize 提交锁、幂等和重放。C09–13 覆盖双 Surface、预准备、保留场景、迟到截图、GPU 满载、隐藏/后台/零尺寸与设备重建。

## 证据与边界

同目录日志前缀 `p2-02b1b-ii-fence-F3-`。在 Packages/SwiftTerm 执行，最终普通测试命令如下。

```sh
swift test --scratch-path ../../.build/p2-02b1b-ii-swiftterm -Xswiftc -strict-concurrency=complete --filter '^SwiftTermTests\.(TerminalRenderAccessTests/testC[0-9][0-9][A-Za-z0-9]+|TerminalRenderFrameTests/test(SynchronizedOutputGatesUntilEndOrDeadline|CopyFrameOnLockOnUnlockOrderingAndHints)|TerminalSessionIsolationTests/testBoundFrameCaptureDiscardsFrameImmediatelyOnMidCopyRebind|TerminalRenderSurfaceTests/testCrossSessionRapidRebindAndSameSessionContinuity|TerminalMetalRendererTests/testHeadlessMetalEmitsNonScreenCompletionNeverSyntheticPresentedAndDeviceRemovalWakesSurfaces)$'
```

- `red.log` 为生产修改前原始输出。用仅测试空接收器模拟基线无撤权接口，过滤 `^SwiftTermTests\.TerminalRenderAccessTests/testC`，6 例 42 次断言失败，非编译失败。后加屏障及回归不计 RED。
- 初查锁屏，未等待，后续检查已解锁。真实 Metal 暴露未提交命令也触发已登记完成回调（`matrix.log`），已修正注册时点。`green.log` 为中间失败，清屏测试时钟修正后 `hold.log` 通过。最终 `final.log` 21/21 通过，含 16 个 F3 用例及 5 个回归。C11 使用真实 Metal 无屏幕目标，C12 使用真实 CAMetalLayer 和可控 GPU 完成/呈现回调。
- `tsan.log` 仅一次，加 `--sanitize=thread` 并换用 `^SwiftTermTests\.TerminalRenderAccessTests/testC[0-9][0-9][A-Za-z0-9]+$`，16/16 通过，无 TSan 报告。严格并发编译仍有范围外既有警告。
- C01/C16 验证至 SwiftTerm 已安装恢复与封读边界。C08 在序列化使用的 readContent 区间及 staged 提交锁内撤权。C15 模拟静默、恢复、重放和重置。真实 Core 的 beforePublishRestore/removeAll、发布授权、断线与 shell 换代、进程级验证留 F4。本段未做真实屏幕像素回读或全量验收。
