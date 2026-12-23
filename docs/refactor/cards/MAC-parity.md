# MAC-parity · Mac 本机终端分屏与搜索（Claude 2026-12-23）

## 用户可见行为（终点线）
1. **本机终端可以分屏**：在本机终端标签按 ⌘D / ⇧⌘D，或者用菜单「向右分屏 / 向下分屏」、工具栏分屏按钮，会在**当前目录**开一个新的本机 shell 分屏。焦点切换、关闭分屏、⌘W 确认、冷启动恢复都与远端 SSH 会话一致。分屏上限沿用 `TerminalSplitTree.maxLeaves`，到达上限后按钮置灰。
2. **搜索时匹配要可见**：⌘F 后：
   - 所有匹配都有高亮，当前匹配用更强的颜色单独标出；
   - 切换上一个 / 下一个时，当前匹配会自动滚动到可见区域；
   - 搜索栏不得遮挡匹配：要么让出内容区域，要么在滚动定位时把搜索栏的高度算进去；
   - 按 Esc 关闭搜索栏后清除高亮，焦点回到终端。
   - 本机会话、远端会话、只读历史这三种都要满足以上行为。

## 现场（体验发现 H2、H3，见 phase-2-evidence/handson-20261223/FINDINGS.md）
- 分屏只在 `SSHTerminalSession+SplitPanes.swift` 中接线（`splitRightRequested`、`canSplitProvider`、`TerminalSplitContainer`）。`LocalPTYSession` 没有接，所以菜单和按钮在前台也是灰的。
- 搜索计数正确（3/4），但看不到高亮；搜索栏盖住了前两行。高亮的模型管线已经存在（`TerminalViewport+Search`、`SearchState`、`TerminalRowMaterializer`、`TerminalColorResolver`），需要查清楚在 Mac 上是哪一环断了。

## 设计要求
- **分屏归属**：先回答「分屏树由谁独占」。这是标签 / 窗口的布局，不是 SSH 会话的私有能力。最好让本机和远端共用同一个分屏所有者，例如把 `TerminalSplitContainer` 上移到与会话类型无关的标签级所有者。不要在 `LocalPTYSession` 里再复制一套 SplitPanes。如果只有上移这一条路，就要迁移远端会话的调用方，并删除远端专用的那一份。
- **搜索**：修复链路中断开的那一环，让 Mac 用与 iOS 相同的共享高亮管线；不要在 Mac 上另画一层覆盖。搜索栏的布局由视图所有者统一处理。

## 测试
- 本机标签分屏：创建、焦点、关闭、到达上限时置灰、冷启动恢复后布局一致；菜单项的 `validateMenuItem` 返回可用。
- 搜索：渲染快照或场景断言，确认匹配单元格带有高亮属性、当前匹配可见且没有被搜索栏遮挡，关闭后高亮清除。至少覆盖本机会话和只读历史两种。
- 交付时附上真机截图（分屏、搜索高亮），放在 `docs/refactor/phase-2-evidence/mac-parity/`。

## 范围外
- 会话列表的 UI 打磨（H5）；
- 「新建 Shell」原位替换（H6）；
- 数据隔离（DATA-isolation 卡正在并行修改 AppModel、各类 Store 和 SFTP 偏好，本卡**不要**改 `AppModel*.swift`、`*Store.swift`、`SSHSFTPSession.swift`；确实避不开时先停下，在结果文件里说明）。
