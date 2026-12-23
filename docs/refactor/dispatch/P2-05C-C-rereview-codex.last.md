**REJECT。上轮 #1、#2、#4、#6 已关闭，#3、#5、#7 仍有缺口。§4.6 删除项有方案依据。**
- **P0** `MacTerminalPastePipeline.swift:320–328`、`SSHShellView+KeyboardAndPaste.swift:411–424` 主窗格写完才捕获兄弟窗格目标，期间换壳会把旧粘贴投给新进程，后续回车也可能先于粘贴到达。
- **P1** `SSHShellView+EventDelegate.swift:190–205` 锚定选区被拒后回退按行号重新选择，裁行后可能选中复用行。
- **P1** `SSHShellView+SemanticShellAndLinks.swift:242–269` 仅拼接快照内的行，长 URL 跨出快照边界仍会截断，测试只覆盖全部可见的情况。
- **P1** `MacTerminalPastePipeline.swift:324–327` 粘贴成功强制回底，违反 `P2-00-interface.md:1758` 的输入跟随开关。
- **P1** `SSHShellView+Viewport.swift:33–39,73–75` 遍历直接子视图中的 `NSScroller`，实际未创建。报告 §4.2 所引 `ITermResizeAndSmoothScrollTests.swift:72–159` 也没有滚动条显示或渐隐断言。