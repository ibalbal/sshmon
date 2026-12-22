**反对原案直接派发。认可“当前显示文本”的产品语义，但仍有一个真实 P0。**

### 1. P0：跨 PTY 覆写仍会串线

反例：旧 PTY 的命令已完成，C、D 之间有三行输出。SSH 换代后保留画面，新 shell 使用光标定位和 `CSI 2K` 擦写中间行。旧 C、D 均存活，读取旧命令就会得到新 shell 的内容。

而且「擦除必然清空标记」不成立。`Terminal.swift:2787,2888–2896` 的 EL 走 `replaceCells`，没有调用 `BufferLine.swift:225` 的 `clear`。

**最小改动**：新 PTY 或实际输出代次变化时，整体作废旧代命令的读取资格，保留画面和单调 ID。同 PTY 同代续接保留。这样甚至不需要断开终点标记。冷恢复必须继承相同的失效语义。

### 2. `semanticMarkers.didSet` 必须保留

- B2a 搜索只关心文本，标记变化本身无需使搜索失效。
- **渲染缓存依赖它**。`TerminalRenderSource.swift:108,194` 按 `contentGeneration` 复用行，`TerminalFrameLineBuilder.swift:130–135` 同时缓存 `semanticMark`。删除后纯 OSC 133 更新可能继续显示旧标记。现有 `TerminalRenderFrameTests.swift:25` 也明确验证此行为。

### 3. 最终裁定

**以上两处调整后同意派发。** 删除全部输出封签与转移逻辑，同代采用自己的 C/D 标记读取当前文本，跨代整体失效。无需增量文本副本或第二套模拟器。