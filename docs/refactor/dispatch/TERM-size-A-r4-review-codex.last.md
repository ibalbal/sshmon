**APPROVE（0 P0，0 P1）**。本次增量修复安全，未发现回归。
- `s.Close()`：独立的 `context.AfterFunc(s.ctx, terminate)` 仍保留，关停路径不受影响。
- 作用域失效：进程存活期间仍受 `Track` 保护，已被失效流程取走的回调不会被 `unlink()` 撤销。
- 退出记录：`pty.Done()` 在 `Wait()`、`s.exited`、退出码及 TTL 设置完成后关闭，解绑时机正确。
- `b.Close()` 不再误杀自然退出的会话，允许 `WriteExit` 正常发送。
- 仅只读静态核查，未修改文件、未重跑门禁。