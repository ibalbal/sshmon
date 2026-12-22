## 05C-A · 返工 2（最后一轮，agy，worktree `sshmon-wt/p2-05c-a`）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 在当前未提交的改动上继续。所有命令都在前台运行，加 `timeout 1200`，不要在后台运行任何命令。不要执行 kill / pkill，不要读 `.git`，不要运行 git。HEAD 的旧文件放在 `.parity-head/` 下。

Codex 对整块做了审查，找出 1 个 P0、4 个 P1。Claude 核实了 P0：`bind(to:)` 在 :232 没有清 IME，只有 `unbind()` 在 :238 清。这些问题和返工 1 不属于同一类，全部采纳。
- 这是本块最后一轮返工。按所有者修，不要在调用点逐个加检查。

### P0 · 会话切换时，旧会话的状态泄漏到新会话（结构性修复）
- 现象：A→B 直接重绑时，A 未提交的 IME 预编辑文本会绘制在 B 的光标位置（`MacTerminalSurfaceView.swift:232–249`、`TerminalRowModel.swift:303–305`）。
- 修法：
  - 把「会话级呈现状态」收拢成一个函数 `resetSessionPresentation()`，内容包括 IME 预编辑、搜索结果和刻度、链接悬停、交互状态、无障碍缓存。
  - `unbind()` 调用它；`bind(to:)` 在会话身份变化时也调用它。删除 `unbind()` 里单独清 IME 的分支。
- 测试：A 处于预编辑状态时重绑到 B，B 的画面和快照里都没有 A 的预编辑内容。

### P1
1. **图层回调要校验图层身份**（`MacTerminalSurfaceView.swift:148–156`、`+Layout.swift:189–205`）
   - 现象：后台撤权排队的换层、拆层回调没有校验当前图层身份，回调迟到时会移除已经重绑的 B 图层，导致黑屏。
   - 修法：回调带上提交时的图层身份或代次，与当前不一致就不处理。这是「标识不同即不复用」，不要另加时间窗检查。
2. **尺寸从零恢复后不再渲染**（`+Layout.swift:239–252`）
   - 现象：尺寸归零后再恢复原尺寸，函数提前返回，`surfacePolicy.drawableSize` 还停在零，窗格不再渲染。
   - 修法：比较的基准用实际下发给 surface 的 drawableSize，不用缓存的布局尺寸。
3. **重开查找栏不重新搜索**（`MacTerminalSurfaceView+Search.swift:57–81`）
   - 现象：重开查找栏时保留了查询文字，但没有重新搜索。
   - 修法：与 HEAD 的 `MacTerminalView.swift:2936–2947` 一致，重开时如果有查询文字，立即重新搜索。
4. **VoiceOver 不会收到更新**（`MacTerminalSurfaceView.swift:427–429`）
   - 现象：`syncAccessibility()` 在生产代码里没有调用方，正常输出和选区变化都不会通知 VoiceOver。
   - 修法：在 surface 发布新的已显示快照时，由视图所有者驱动无障碍同步，节流规则沿用适配器已有的。删除这个无人调用的公开方法。
   - 测试：通过真实的快照发布路径触发通知，不允许手动调用适配器。

每项都先写失败测试再修复。在报告末尾追加「返工 2」，然后停止。
