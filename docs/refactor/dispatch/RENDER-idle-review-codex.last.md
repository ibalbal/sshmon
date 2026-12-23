**APPROVE**（只读审查，未重跑测试）

1. **P2**：GPU 完成回调和呈现回执同时丢失时，看门狗会无限延期，最后一帧可能停住。旧实现也有此风险（`TerminalFrameScheduler.swift:281-284`）。
   ID 与完成时间在同一锁内成对更新，乱序回调不会覆盖较新记录（`TerminalRenderSurfaceMailbox.swift:220-223`）。新内容无需等待旧回执。
2. **换 Fake 合理**。离屏窗口确实持续报告丢帧，原断言保留。HUD 仍使用真实 Metal，验证 600ms 内零额外提交。
   **P2**：HUD 忽略等待上屏的布尔结果，锁屏时还会暂停渲染，因此真实上屏覆盖并非无条件成立（`TerminalRenderIntegrationDiagnosticsAndAccessibilityTests.swift:223-244`）。
3. **未发现补丁式写法**。修复集中在邮箱与调度器，旧分支已删除，没有生产环境特判或放宽断言。