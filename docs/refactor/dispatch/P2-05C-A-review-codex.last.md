**REJECT（只读静态审查，1 项 P0、4 项 P1）**
- **P0** `MacTerminalSurfaceView.swift:232–249`、`TerminalRowModel.swift:303–305`：直接 A→B 重绑未清理 IME 预编辑文本，A 的未提交内容会绘制到 B 的光标位置。
- **P1** `MacTerminalSurfaceView.swift:148–156`、`MacTerminalSurfaceView+Layout.swift:189–205`：后台撤权排队的换层、拆层回调未校验当前图层身份，迟到后可移除已重绑的 B 图层，导致黑屏。
- **P1** `MacTerminalSurfaceView+Layout.swift:239–252`：尺寸归零后恢复原尺寸提前返回，`surfacePolicy.drawableSize` 仍为零，窗格停止渲染。
- **P1** `MacTerminalSurfaceView+Search.swift:57–81`：关闭查找清空 Core，重开保留查询文字却未重新搜索，回车仅导航空结果。HEAD `MacTerminalView.swift:2936–2947` 会重新搜索。
- **P1** `MacTerminalSurfaceView.swift:427–429`：`syncAccessibility()` 无生产调用，正常输出和选区更新不会触发 VoiceOver 通知，测试仅手动调用适配器。