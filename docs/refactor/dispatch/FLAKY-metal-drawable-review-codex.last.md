## 审查结论：维持 REJECT

**原门禁的地址相等属于无效断言，现有证据不足以认定产品重复呈现旧画面。但三缓冲背压存在独立的潜在漏绘问题，需要单独处理。**

### a）相邻 drawable 相同意味着什么

以下行号均指 `MetalTerminalRenderer.swift`。

- **55–82、240–241、348–356**：真实 DisplayLink、模拟 tick 和调度器同步绘制均经过 `MTKView.draw()`，再由 delegate 调用 `renderFrame`。没有发现绕过 MetalKit 生命周期的生产调用。Apple [currentDrawable 文档](https://developer.apple.com/documentation/metalkit/mtkview/currentdrawable)明确说明，绘制回调返回后才会更新该属性。
- **396–421、439–456**：每次成功绘制都重新获取 drawable 和 pass descriptor，清屏、构建绘制数据、编码、提交并请求呈现。**没有发现缓存上一帧 drawable 或跳过重新编码的路径。**
- 原门禁 `swift-swiftterm.out` 仅证明第 1、2 帧 `ObjectIdentifier` 相等。Swift [官方契约](https://developer.apple.com/documentation/swift/objectidentifier)明确限定身份比较仅在实例生命周期内有效。原测试没有持有实例，地址复用完全可能，但 agy 报告将其确定为 malloc ABA，证据不足。

另一个关键点是 **456 行的 `onDidPresentDrawableForTesting` 只证明已提交呈现请求，不能证明已经上屏**。即使回调次数正确，也不能排除丢帧。

### b）产品与测试应如何处理

**无需针对地址相等修改产品。删除 `drawableID` 断言和逐帧 GPU 栅栏。**

但不能简单恢复四次紧循环并要求四次提交。第 114、373–380、428–437 行明确实现了三槽非阻塞背压，第四次可能合法延后。

这里还有一个真实的设计风险：信号量获取失败后、`markPendingRedraw()` 之前，最后一个 GPU completion 可能已经执行完 `consumePendingRedraw()`，导致重绘请求无人唤醒。见 `MetalTerminalRenderer+Encoding.swift:180–192`。**这是可推导的漏唤醒窗口，尚不能认定为本次失败根因。** 最小结构性修复是在渲染器内统一管理在途帧计数和待重绘状态，在同一把锁下完成申请、释放与重绘决策。

建议门禁分开验证：

- **正常滚动**：使用真实 DisplayLink 节奏，每个有效 tick 一次提交，视口精确推进 6 pt，dirty 消费、无恢复。通过 `addPresentedHandler` 和 `presentedTime > 0` 验证实际呈现，设置整体超时。
- **背压恢复**：确定性制造三槽占满，验证释放后无需新增输入即可呈现最新视口，不永久卡住。禁止逐帧排空 GPU。

### c）`drawableID` 的确切语义

Apple [drawableID 文档](https://developer.apple.com/documentation/metal/mtldrawable/drawableid)及本机 SDK `MTLDrawable.h:55–59` 确认，同一所有者创建的 drawable 从 0 开始，每新建一个递增 1。

**它是 drawable 创建序号，不是呈现代次。** 没有契约保证每次 `nextDrawable()` 都新建对象，也不能据此证明内容变化或实际上屏。[presentedTime](https://developer.apple.com/documentation/metal/mtldrawable/presentedtime) 才明确区分已呈现和未呈现、被丢弃的帧。

因此，agy 的严格递增断言仍然测错了对象，逐帧栅栏则掩盖了背压场景。

本次仅做静态只读审查，核对了原失败日志和 SDK 契约，未运行 git、测试或修改文件。