# 复审 2：05C-D 收尾 fix2（只读；只报 P0 / P1，≤ 6 行，节省额度）
卡：/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-05C-D-fix2-agy.md；报告在 p2-05c-d.md 末尾「收尾 fix2」一节，含 11 处 writeTarget 捕获点清单。

你上一轮报了 5 条，处理如下：
- 第 1、3、4、5 条按卡中第 1–4 项修复。第 3 条（多窗口记录拼接）改用新模型：工作台窗口只保存位置和选中项，标签由 App 统一保存。
- 第 2 条（副窗口改写主窗口的选中项）是旧代码就有的问题，转入 05D。

请只核对两件事：
1. 这 4 项是否已修好。
2. 是否引入新的 P0 / P1，尤其是 schema v2 的恢复往返，以及关窗时的 unbindSurface / rebindSurfaceIfNeeded。

Claude 初判：APPROVE。
