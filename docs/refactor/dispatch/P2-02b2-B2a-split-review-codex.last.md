## 结论：调整后派发

两卡现有文件白名单**没有交集，但 P 漏了一个必改文件**。S 的白名单足够，需要补充实现约束。调整后可并行。

### 1. 文件归属审查

| 文件 | 归属及结论 |
|---|---|
| `ActivityDetector+Plugin.swift:11–75` | **必须补入 P**。`handle` 对 `TerminalSignal` 穷举，新增 `.progress` 后会编译失败。原 dispatch §2.2 已允许修改。 |
| `TerminalStateGuard.swift` | 维持 P 独占，仅改 `TerminalParseEvent`。S 可使用现有 `withViewportMutation`、`resolveSearchHighlightIndex`，无需修改此文件。 |
| `TerminalSessionTypes.swift` | 维持 S 独占。P 可在 `TerminalSignal.swift` 定义 `TerminalProgressState`。`ActivityDetector.swift:45` 已有 `oscProgressBusy`，无需新增会话状态。 |
| `TerminalSessionEventHandler.swift:41–113` | 维持 P 独占，实际 `processParseEvents` 在此。 |
| `TerminalSessionParserDriver.swift:33` | 两卡均无需修改。已有 `searchGenLock`，搜索方法实际在 `TerminalSessionTextAndSearch.swift:406–427` 的扩展中。 |
| 测试 | 无冲突。旧构造器的四处测试调用均在 S 已列的 `TerminalSessionViewportAndSearchTests.swift:265–274`。现有恢复、撤权测试只读取 `matchCount`，无需迁移。 |

### 2. 建议补入卡片的最小约束

- **P**：在 `ActivityDetector+Plugin.handle` 接入五态映射，复用 `applyProgressReport` 和已有状态协调逻辑。其余插件已有选择性忽略无关信号的分支，未发现其他必须修改的穷举入口。
- **S**：明确允许重构 `TerminalViewport.swift` 内两个高亮 setter 和滚动逻辑，提取共用的锁内操作。当前三个公开方法各自加锁，串调无法满足原子提交。搜索元数据放在 guard 管理的 viewport 内，直接复用 `TerminalHighlightIndex.sorted`，避免新增命中集合。`SearchService.swift` 已有独立搜索快照，建议移出本卡白名单，避免引入第二份状态。
- **S**：明确查询代次检查与最终提交不可分离，导航按 MainActor 受理顺序入队。现有 `searchGenLock` 先检查、后安装高亮的写法存在迟到覆盖窗口。定位后通过已有 `applyDirectState` 同步 `state.scroll`，无需扩大 `TerminalSessionCore.swift` 白名单。

### 3. 与前置机制的兼容性

- **B1 锚定选区**：搜索不得借用或清空 `selection`。定位应纳入现有 `scrollRevision` 机制，防止迟到的输入跟随把搜索视口拉回底部。
- **Q2 历史身份**：复用 `sessionRow(at:)` 和逻辑行映射。切换备用屏后须防止返回主屏时旧高亮复活，不能仅依赖 `linesTop` 平移。
- **2b-1b-ii 撤权与历史只读**：保留 `canRead`、`scope.isLive` 和既有渲染撤权边界，提交及返回时核验授权；不得使用写权限或 `!isEnded` 限制搜索。P 沿用现有事件来源及实时副作用门禁。

**派发前最少改动**：P 增列 `ActivityDetector+Plugin.swift`，S 补明原子提交、代次、滚动同步和撤权约束。无需共享任何新增可写文件。

以上为只读源码审查，未运行 git、构建或测试。