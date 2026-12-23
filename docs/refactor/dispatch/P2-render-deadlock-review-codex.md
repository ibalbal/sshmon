# 审查：渲染授权锁 ABBA 死锁修复（只读；只报 P0 / P1，≤ 6 行，节省额度）
卡：docs/refactor/dispatch/P2-render-deadlock.md
证据：docs/refactor/phase-2-evidence/render-deadlock/deadlock-20261223-0824.sample.txt
报告：docs/refactor/cards/P2-render-deadlock.result.md
改动：git diff（SwiftTerm 渲染路径 10 个文件）

请核对以下几点：
1. sample 里的三线程环是否已经从结构上消除：CA 回调只取 published 这把叶子锁；commit 的 handoff 留在 gate 内作为撤权栅栏。
2. 还剩的锁序风险：
   - gate 持有期间要调 Metal / CA，同时 observe / remove 也走 gate（主线程）。有没有哪条框架回调路径或主线程路径会在持有 CA 锁时等 gate？
   - 颜色缓存改用分量作 key、缓冲池在锁外释放旧设备、图层驱动的 superlayer 读取移到锁外，这些是否改变了原有行为？
3. 撤权语义：revoke 返回后，是否不会再有 handoff 执行。
4. 是否有补丁写法或吞错。

Claude 初判：APPROVE。
