**REJECT**。GPU completion 归还名额的方向正确，但仍有以下反例。静态只读审查，未运行测试或 Git。

**P0｜同步重入绑定可能绕过物理图层隔离**
- `TerminalSurfaceRenderAccess.swift:68–71,167–194`，`TerminalRenderSurface.swift:80–85`。
- A→B 时，邮箱先更新身份、再通知观察者。若观察者同步重入 `bind(B)`，内层认为是同会话，直接复用 A 的图层；外层因绑定代次变化跳过换层。
- 已提交的 A 帧仍可能显示在 B 上。代次检查只能阻止快照发布，无法撤回已提交的像素。此为既有路径，尚未确认当前 App 会触发该重入。

**P1｜系统 drawable 池耗尽可能阻塞整个窗口**
- `TerminalRenderSurface.swift:278–295,423`，`TerminalMetalLayerSwapDriver.swift:233–241`，`TerminalWindowRunLoopRuntime.swift:128–134`。
- GPU 已完成但三个 drawable 仍由 CA 持有时，软件计数允许继续获取。Apple 明确说明[池耗尽会阻塞调用线程](https://developer.apple.com/documentation/metal/onscreen-presentation)，[超时为 1 秒](https://developer.apple.com/documentation/quartzcore/cametallayer/allowsnextdrawabletimeout)。
- 同窗窗格串行渲染，其他窗格也会停顿。退避还使用获取前的 `now`，超时返回时最长 250ms 的退避已经过期，可能连续阻塞。未发现直接阻塞主线程的证据。
- `TerminalRenderOcclusionTests.swift:137–151` 的假池没有模拟 CA 继续持有 drawable，无法排除此风险。

**P1｜迟到的真实上屏可能永久留下旧快照**
- `TerminalSubmissionRecordRing.swift:47–55`，`TerminalRenderSurfaceMailbox.swift:298–325,339,366`。
- B 帧超时后 watchdog 消耗其待呈现记录并重提同一场景。原 B 随后真实上屏，快照已取不到，却仍清除重试目标。重提帧再被丢弃，且无后续输出或闪烁时，屏幕是 B，快照仍是 A。
- 硬件路径没有把 GPU 完成误当上屏，但真实上屏与快照仍可能失配。

**P2｜锁内仍存在外部闭包调用**
- `TerminalRenderSurfaceTypes.swift:56–59` 的公开 `update` 在锁内执行调用者提供的 `transform`，重入 `current` 即可自锁。属于既有违规，新 `advanceBinding` 已避开该问题。修改的邮箱锁体未发现新增框架调用或观察者通知。

**名额守恒检查通过**
- `TerminalSessionIsolation.swift:284–291`，`TerminalRenderSurface.swift:419–436`，`TerminalMetalRenderer.swift:307–366`。生产后端提交成功与拒绝路径互斥，完成动作独立于 surface 生命周期并捕获原图层身份。设备失效、旧代次完成和销毁路径均未发现双还或漏还。