P2-04 返工 1 收尾（只这一项，小任务）。依据：契约 `docs/refactor/cards/P2-00-interface.md` §5.2.1「基线按场景对齐」（2026-12-14 新增）。

现状：返工 1 唯一未通过项是 UX #2 冷启动 `ux2_cold_kernel_only_to_pres` P95 46.21 ms，对比的是**离散输入**的探针基线 35.35 ms + 0.5T。冷启动新窗口与离散输入不是同一场景，基线不合法。

要做：
1. 在独立探针 `docs/refactor/phase-2-evidence/p2-04-r1-probe/`（零 AirTTY/SwiftTerm 代码）加「冷启动新窗口首帧」场景：与内核基准同样方式新建 `NSWindow` + backing `CAMetalLayer`（同最优配置：3 drawables、framebufferOnly、opaque、sRGB），从创建开始计时到首个含目标内容的非零 `presentedTime`，≥ 1000 次，记录 P50/P95/P99/max、超时数、丢帧数。
2. 内核 `ux2_cold` 改为与该基线比较：P95 ≤ 探针冷启动 P95 + 0.5T，`timeout == 0`。只改基准里这一项的基线来源，不得改动其他条件的阈值、样本数或断言。
3. 若仍超限：查内核冷启动比探针多做了什么（如首帧前的管线/图集准备是否可提前到窗口映射期间），修内核，不改阈值。
4. 前台运行前检查屏幕未锁定、测试窗口在最前；若被锁屏或弹窗打断，记录后直接结束，不要等待。
5. 在 `docs/refactor/cards/P2-04.result.md` 第十一节补「11.x 冷启动基线对齐」：探针数据、内核数据、结论，并更新 UX #2 与功能 #14 的判定。证据 `docs/refactor/phase-2-evidence/p2-04-r1b-*`。

约束：只用 Gemini 4 Neon (XHigh)；不要 monitor，最多 1 个子 agent；不 commit、不 push；只改 `Packages/SwiftTerm/**` 中基准与（必要时）冷启动相关代码、探针目录、P2-04 结果文件。改了生产代码则重跑 SwiftTerm Debug + TSan + `./scripts/test-all.sh`（须 PASS）。
