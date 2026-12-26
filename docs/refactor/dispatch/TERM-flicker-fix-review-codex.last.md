**上轮 P1 已闭环。** 已只读核对 `7b904127..12d18f3c` 两个文件的增量。

- `TerminalContainer.swift:200–204`：先 detach，再判定剩余外部 hold，挂载顺序正确。
- `MacTerminalFlickerStructuralTests+StageAndContainer.swift:403–431`：覆盖跨尺寸回收、首次附着 frame、零残留 hold 及真实外部暂停保留。

本轮未发现新的阻断问题。未重跑 GUI 测试，结论基于增量源码审查及所提供的验证结果。

VERDICT: APPROVE (P0: 0 | P1: 0 | P2: 0)