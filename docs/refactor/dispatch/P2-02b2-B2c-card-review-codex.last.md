**结论：调整后派发。** 所有者裁定正确，无需重做架构，但白名单和换代规则必须补齐。

### 1. 设计裁定

- **语义归 SwiftTerm，Core 负责交付。** 保留原始 `semanticMark` 给现有插件，另增携带块 ID、命令、退出码的首次完成值事件。现有 D 即使重复也通知 delegate，而 A 也可能隐式结束 running 块（`Terminal.swift:2154–2155`、`SemanticShellIntegration.swift:46–51,112–120`）。两条路径应汇入同一引擎完成转换，明确 A 补结束时退出码为 nil。
- `semanticRevision` 不能直接照搬 tracker 缓存版本。运行中输出范围、裁行及重排也会改变定位（`SemanticShellIntegration.swift:129–141,240–259`）。引擎统一提供轻量变化信号，同片完成事件使用片末可读取版本。
- 端口复用现有探测与提示基线，独立于 AI 分类。仅禁止 replay 调度仍会让下一段无关 live 输出重新提示历史端口。

### 2. 白名单调整

| 文件 | 裁定 |
|---|---|
| `TerminalSessionPlugin.swift:15–50,65–68` | **必加**。State 实际定义及标准插件注册处。 |
| `TerminalSessionParserDriver.swift:205–214,393–428` | **必加**。输出代次边界、探测准入、统一发布 modes/revision。 |
| `TerminalSessionProbes.swift:54–56,81–107` | **改为必选**。基线、调度与结果撤销；注意空插件时没有探测定时器。 |
| `TerminalHints.swift:88–141` | 建议加入，复用私有 `HintProbe` 的多候选基线及消失重置机制。 |
| `Buffer.swift:29,564,808,1610`、`TerminalStateGuard+Semantics.swift` | 放开语义失效、身份边界及原子读取职责。 |
| `TerminalSliceTests.swift:132,169`、`TerminalProgressReportEventTests.swift:197` | 明列原始事件序列断言迁移。生产穷举分支仅发现已列的 `TerminalSessionEventHandler.swift:56`。 |

若采用现有分析结果一次共享，再允许 `ActivityDetector+Plugin.swift:173–181`、`TerminalSessionScreenReader.swift`，避免重复分析。

### 3. 与前卡兼容

- **B1**：逐事件复用 `canEmitLiveSideEffect`，保持 delivered/parsed 双屏障；完成通知不要求写权限。区分可写代次与输出代次，旧代回放合法。
- **B2a**：沿用片间读取及 `canRead` 前后校验。`Terminal.swift:6722` 读取展示缓冲，而 `TerminalStateGuard+Session.swift:52` 读取活动缓冲，备用屏和 DEC 2026 下不能混拼坐标。
- **B2b**：统一发布覆盖配置、冷恢复和同步输出超时。恢复只建立语义及端口基线，禁止回调。无需另建配置或恢复流程。

### 4. 块身份最简方案

**Terminal 持有跨 Buffer 生命周期单调递增的块 ID，换代只切断旧活动块关联，保留画面。** 新 PTY、实际输出代次切换时执行；同 PTY 同代续接保留。冷恢复继承存档 ID 高水位，重建 Buffer 不回退。现有 `resetParserState()` 只清解析残片，tracker 的 `reset()` 也未清行 marker，单调常规计数或单独 reset 均不足（`TerminalStateGuard+Session.swift:6`、`SemanticShellIntegration.swift:27,179–184`、`CheckpointScreen.swift:63,104`）。

另须保证跨 Core 的 `(blockID, revision)` 不碰撞，因契约读取参数无 sessionID。建议 revision 使用进程内唯一版本号。补测旧代回放后新代孤立 D、跨 Core 同号、重建缓冲及历史端口遇无关 live 输出。

仅静态审查，未修改文件、运行 git 或测试。