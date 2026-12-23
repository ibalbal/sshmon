**APPROVE｜未发现 P0 / P1。**
- `TerminalRenderAccess.swift:40–90` 已结构性切断采样中的锁环，未发现持 CA 锁反向等待 gate 的生产路径。
- commit 与 revoke 共用 gate，撤权返回后旧票据无法再执行 handoff。
- 颜色缓存、缓冲池及图层改动未发现行为回归，未新增补丁式分支或吞错。
- 仅静态复审，真实 Metal 与亮屏双轨验收仍待执行。