# 审查：P2-06C-E 共同删除（只读；只报 P0 / P1，≤ 6 行，节省额度）
卡：docs/refactor/dispatch/P2-06C-E-codex.md
报告：docs/refactor/cards/P2-06C-E.result.md
改动：git diff（47 个文件，+915 / −2666）

请核对：
1. 行为没有回退：
   - Kitty 裁剪与直传，锁预算 ≤ 0.5 ms
   - DEC 2026
   - OSC 9
   - 语义修订
   - checkpoint 的所有权与存档恢复
   - Sixel、选择、搜索
   - Mac `MacTerminalSurfaceView` 的改动
2. `Terminal` 现在持有非可选的 `unowned let stateOwner`，只能由 `TerminalStateGuard` 构造。核对两段式初始化（`parser: Terminal!`）有没有在初始化完成之前就被访问的路径，以及 unowned 引用会不会在 guard 释放之后仍被访问。
3. 删除的 `HeadlessTerminal`、`LocalProcess`、`Pty`、`Buffer(snapshotOf:)`、Coalescer 旧接口、`TerminalSessionInputAdmission`、`onDeliverInstruction`，在 App / SSHMonKit / iOS 中确实没有生产调用方。
4. 测试迁移：有没有删掉仍然覆盖生产行为的用例，或者用测试特例掩盖行为变化。
5. 有没有补丁写法，或者吞掉错误。

Claude 初判：APPROVE。
