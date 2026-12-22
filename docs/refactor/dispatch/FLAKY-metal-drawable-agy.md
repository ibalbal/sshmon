## 不稳定测试修正 · Metal drawable 身份断言（agy，单进程）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 主仓库 `/Users/y/data/ios/sshmon`，只改 `Packages/SwiftTerm/Tests/SwiftTermTests/TerminalRenderingAndMetalTests.swift` 中 `testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll`（约 261 行起）。

**缺陷**：断言「相邻 VSync 帧不得复用同一 CAMetalDrawable」依赖系统实现细节（CAMetalLayer 不保证相邻帧换 drawable），在机器负载高时偶发失败（门禁 `sshmon-wt/p2-06b/.build/test-all/20261221-221300-93658`；BACKLOG 2026-12-12 条目要求新测试不得断言 drawable 身份，至今未清）。

**要求**：测试要证明的产品行为是「平滑滚动时每个 VSync tick 都经 `MTKView.draw()` 真正呈现一帧、不重复呈现同一份已呈现内容、不卡住」。改为断言这些可观察行为（例如每个 tick 都触发一次 present 回调、呈现次数等于 tick 数、每帧对应的视口 / 滚动偏移按步推进或渲染代次递增），删除 drawable `ObjectIdentifier` 互不相等的断言。不得用 sleep / yield / 放宽重试掩盖，不得删除整个测试。

**验证**：`cd Packages/SwiftTerm && swift test --filter TerminalRenderingAndMetalTests` 通过；该用例连续 20 次通过（并发跑一个 CPU 压力进程时也通过，记录命令）。报告写到 `docs/refactor/phase-2-evidence/flaky-metal-drawable.md` 后停止。不读 `.git`、不运行 git。
