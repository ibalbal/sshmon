**REJECT（只读审查，2 个 P0、1 个 P1）**
- P0 `TerminalSessionLifecycle.swift:114–116`：公开的 `close()` 仍可绕过 `expecting`，直接结束当前进程。
- P0 `TerminalSessionLifecycle.swift:325–328,402–407`：身份校验后裸调 `transport.close()`，若换壳事件因背压尚未送达 Core，仍可误杀新进程。`AirTTYPTYActivity.swift:433–434` 发送关闭帧时未校验代次。
- P1 `TerminalSessionLifecycle.swift:265–283,291–302`：不同 mode 覆盖 `pendingForget`，并发重试可争用同一 `failedRemoval`，导致一次删除成功、另一次误报 `.removalFailed`。