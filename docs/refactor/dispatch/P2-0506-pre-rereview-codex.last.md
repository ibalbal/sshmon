**APPROVE。上轮 P1 已关闭，未发现新增 P0/P1。**
- `TerminalSessionLifecycle.swift:113–115、211–214` 未确认关闭保留原许可及 Core，回归测试覆盖再次附着、幂等及撤权。
- `Terminal.swift:2855、2862、6571、6616` 清回滚与鼠标编码均已收敛至共享实现。
- 本轮仅静态只读复审，未重跑测试。