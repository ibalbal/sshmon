**结论：调整后派发。** Claude 的所有者裁定正确，主要问题是白名单过窄，以及冷恢复后的颜色来源缺少明确裁定。

### 1. 架构裁定

保留单进程、B2c 串行。`ParserDriver` 独占配置排序、合并、结算及 OSC52 策略，SwiftTerm 独占实际引擎状态，writer 独占远端 resize 单槽，职责合理。

建议再简化两点：

- `resize(_:)` 作为布局增量合入最新有效配置，不自行生成完整配置 revision，不覆盖待提交的颜色等字段。去重须对照实际网格，避免回放 DECCOLM 改为 132 列后，用户改回 80 列被吞掉。
- `TerminalGuardPalette` 继续负责不可变快照发布，主题默认值与 OSC 覆盖直接归 `Terminal`，避免 guard 再维护一份可变调色板。

### 2. 白名单必须调整

| 文件 | 必要修改 |
|---|---|
| `Terminal.swift` | **必须新增。** 主题默认色存储、颜色属性观察器、调色板重建、OSC 110/111 和 reset 均在此。现有实现硬编码系统默认色。112 可沿用注册处理器机制，无须改解析器。 |
| `TerminalSessionCore.swift` | 放宽至初始化注入及 `mapCursorStyle` 复用。当前仅初始化 cursor、scrollback，未向 driver 注入初始 OSC52 策略。 |
| `TerminalSessionTypes.swift` | **必须新增。** `clipboardCopy` 只有 `(Data) -> Void`，无法区分允许与待确认。由 Claude 明确兼容的确认回调契约，同步放行 `TerminalSessionTestHelpers.swift`。无需新增 feedback 枚举及其穷举分支。 |
| `TerminalSessionInputGate.swift`、`TerminalSessionTransportWriter.swift` | **必须新增。** 现有 resize 发送前只检查 `isInputClosed`，不能证明在线且仍属原附着。复用 B1 的附着、连接代次，在实际发送前复核。 |
| `TerminalSessionEventHandler.swift` | 放宽至 `.attached`、`.replayEnded`、重连及结束分支，处理延后协调和未结算请求。 |
| `TerminalStateGuard.swift`、`TerminalViewport.swift` | 放宽 `didRestoreState()` 及锁内裁行失效处理。现有选区部分裁掉会截断保留，搜索采用延迟身份验证，没有统一主动失效入口。若要求立即清理命中，另放行 `TerminalViewport+Search.swift`，复用其私有清理逻辑。 |

另建议允许 `TerminalGuardImageRelayout.swift` 做必要的提交协调，现有 `setCellMetrics` 会自行分片发布。

### 3. 与前置卡的边界

- **B1**：本地配置与远端准入分离，禁止把 `allowsLocalResize` 当在线凭据。保留实时事件逐项检查及原 writer 单槽。
- **B2a**：沿用 `linesTop`、行身份和搜索 generation。保留仍有效的阅读锚点与命中，不另建索引，不抢 `scrollRevision` 所有权。
- **2b-1b-ii**：`TerminalSessionRestoration.swift:289` 的发布成功回调是协调起点，须覆盖 historyOnly、无托管 PTY、损坏回退、撤权及取消路径。不得提前授权渲染或绕过存档发布令牌。
- **需 Claude 明裁**：`CheckpointMetadata.swift:211–216` 只保存颜色值，`didRestoreState():360–369` 靠比较推断来源，无法区分主题默认色与同值显式 OSC。规格禁止修改 `Checkpoint/**`，因此本卡应明确旧存档来源推断的兼容边界；若要求跨冷恢复精确保留来源，须另开存档契约卡。

以上为只读静态审查，未运行 git 或测试。