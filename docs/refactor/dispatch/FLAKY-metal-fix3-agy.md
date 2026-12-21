## Metal 帧节奏 · fix3（agy，单进程；在现有未提交改动上修改）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 依据 `docs/refactor/dispatch/FLAKY-metal-fix2-review-codex.last.md`（Claude 采纳）。主仓库 `/Users/y/data/ios/sshmon`，文件范围同 `FLAKY-metal-drawable-fix2-agy.md`。**更正**：fix2 卡要求「删除超时等待路径」是 Claude 的错误——缩放时的有界等待是产品语义，须保留。

1. **恢复缩放有界等待，放进单锁所有者**：普通帧槽满立即返回并登记待重绘；仅当 drawable 尺寸变化且 `presentsWithTransaction` 时，在同一把锁上（例如 `NSCondition` 作为唯一状态锁）按固定截止时间循环等待槽位释放，最多 16 ms；释放槽位时通知等待者；超时仍在锁内登记待重绘。不得恢复信号量。恢复 `lastPresentedDrawableSize` 一类必要状态。
2. **撤销 `draw(in:)` 入口新增的无条件 `driver.pause()`**（`MetalTerminalRenderer.swift:396–398`）。
3. **漏唤醒回归须有真正的 RED**：用可控的状态转换（例如对帧节奏状态的纯值类型 / 小型状态机做确定性测试：槽满登记待重绘 → 最后一个在途帧释放 → 必须产生一次补画请求），证明旧实现的「先 wait 失败、后标记」顺序会漏唤醒而新实现不会；不得向生产代码加测试分支。缩放等待补测：尺寸变化 + 槽满 → 释放后在截止前取得槽位并提交；超时 → 登记待重绘。
4. 报告准确限定结论：headless 环境下滚动测试证明的是提交与视口推进，不宣称验证了每个真实 VSync 上屏。

验证：`swift test --filter TerminalRenderingAndMetalTests` 全绿；相关用例空闲与 6 进程压力下各 20 次；`--sanitize=thread` 一次。报告覆盖写入 `docs/refactor/phase-2-evidence/flaky-metal-drawable.md` 的「fix3」节后停止。不读 `.git`、不运行 git。
