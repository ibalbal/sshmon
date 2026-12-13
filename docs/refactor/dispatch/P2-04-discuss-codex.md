你是 Codex，这次**只做讨论与审阅，不改任何文件**（只读）。请用中文回答。

背景：AirTTY 分层重构阶段 2。规格 `docs/refactor/PLAN.md`（§0.1、§1、阶段 2）、契约 `docs/refactor/cards/P2-00-interface.md`（§1 三线程模型、§5 渲染拷贝/共享渲染/滚动、§9.2 自适应刷新率、§10 删除清单、§11）、P2-03 交接 `docs/refactor/cards/P2-03.result.md`「P2-04 · 增量帧」。P2-03（`TerminalStateGuard`、`TerminalRenderSource.copyFrame`、`TerminalRenderFrame`）已提交。会话核心 `TerminalSessionCore`（P2-02b-1b）尚未实现；App 迁移到 Core 是 P2-05（macOS）/P2-06（iOS）。

Claude 要写 **P2-04（共享渲染）** 的执行卡，交给另一个执行代理。现在想让它和 P2-11 返工（连接层）、随后的 P2-02b-1a（连接层）**并行**。请对照**当前代码**回答：

1. **现状梳理**：`Packages/SwiftTerm/Sources/SwiftTerm/Apple/Metal/*`、`Apple/TerminalDisplayScheduler.swift`、`Apple/AppleTerminalView.swift`、`Mac/MacTerminalView.swift`、`iOS/*`，以及 App 中 iOS 的 `MobileTerminalRowShaper`、`MobileProceduralGlyphRenderer`、`MobileTerminalView*` 等：现在 macOS 与 iOS 各自怎么排字、怎么画（Metal / CoreGraphics / MTKView / display link）、在哪个线程、喂数据的路径。列出与契约 §5.2 的差距（文件:行）。
2. **范围建议**：契约 §5.2 要求 `TerminalRowModel` + `MetalTerminalRenderer`（每窗格一个 `CAMetalLayer`，窗口渲染线程 `CAMetalDisplayLink`，不再用 `MTKView`）+ 渲染线程帧调度器，并删除 CG 路径和 Metal 开关。但在 Core 尚未存在时，旧视图仍在主线程直接 feed `Terminal`（guardedParser 关闭）。Claude 的倾向：P2-04 只**新建**共享渲染器（从 `TerminalRenderSource` 取帧，用真实 guard 喂数据的测试验证），把「视图接线、删除旧主线程 feed、删除 `Terminal.guardedParser` 与 CG 路径」移到 P2-05/P2-06。请评价：这是否合理？有没有更好的切法（例如先让新渲染器能被旧视图以 guard 方式使用，而不需要 Core）？哪些删除现在就能做而不会让 App 失去功能？
3. **并行冲突**：P2-04 会改哪些文件；与 P2-11 返工（`SSHMonCore/Connection/**`、`mesh/**`、`App/Tests/SSHMonAppTests/MeshAppTests.swift`）、P2-02b-1a（`Connection/**`、`Testing/FakeTerminalPTYTransport.swift`、两个 App 会话文件）、P2-02b-1b（`SSHMonCore/Terminal/**`、SwiftTerm 的 `resetParserState` 与选区快照接口）是否有文件重叠。
4. **验收**：怎样在不接 App 的情况下可证伪地证明渲染线程、增量拷贝、行缓存、DEC 2026、自适应刷新率（§9.2）正确且不阻塞主线程；哪些指标只能留到 P2-08。注意已知的不稳定测试 `testMetalDisplayLinkFramesRotateDrawablesAcrossSmoothScroll`。
5. 风险与需要用户拍板的问题。

输出：现状表、推荐范围（做/不做/移交）、文件白名单、验收清单、风险与问题。引用代码给 文件:行。
