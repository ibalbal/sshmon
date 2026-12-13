你是 Codex，这次**只做设计讨论，不改任何文件**（只读）。请用中文回答。

你之前写过 `docs/refactor/dispatch/P2-04-discuss-codex.last.md`。Claude 据此补了契约 `docs/refactor/cards/P2-00-interface.md` **§5.2.1**，并写了执行卡 `docs/refactor/dispatch/P2-04-agy.md`（将交给 agy 以 swarm 三个子任务并行实现）。用户要求：方案以**好的架构和后期好维护**为准，不只是能跑。

请对照当前代码审这两份文档的**设计**，重点回答：
1. **唤醒接口** `TerminalRenderInvalidation` / `TerminalRenderBinding`（guard 为唯一生产者）：API 形状、合并语义、与 `CAMetalDisplayLink` 暂停/恢复的配合是否最简且不易出错？有没有更好的形状（例如把「脏标志 + 唤醒」做成渲染端持有的单一对象）？guard 内部在哪些点发通知最不容易漏（集中在一处 vs 分散在各 API）？
2. **内容与呈现分离**：`TerminalPresentationState` 的字段与边界；呈现变化时复用上一帧的做法会不会让 RowModel 与 renderer 的状态机复杂化？更好维护的分层（例如 Frame → RowModel 产出不可变「场景」，renderer 只做编码）？
3. **帧补充数据**：`palette` 与 `images` 放进 `TerminalRenderFrame` 的方式（版本号、引用、生命周期、内存），图片资源何时释放；是否会让 `copyFrame` 持锁超 0.5 ms；有没有更好的资源交接方式。
4. **新旧共存期**：新实现放内部命名空间、旧 Metal 代码保留到 P2-05。底层抽取（atlas、栅格器、pipeline）同时被新旧调用——这会不会让 P2-05 删除时牵连太多？是否应该让新实现完全独立、P2-05 一次性删旧，还是现在就共享底层？给出你认为后期最好维护的做法。
5. **着色器构建期编译**：SwiftPM（`swift build`/`swift test` 命令行）与 Xcode 对 `.metal` 的处理差异，现实可行的方案是什么。
6. **swarm 拆分**：A/B/C 三个子任务的文件归属与接口先行是否合理，会不会互相等待或冲突；如何调整。
7. 卡里任何你认为过度设计、遗漏或会导致返工的地方。

输出：每点给出结论（保持 / 修改 / 替换）、理由、代码证据（文件:行），以及可直接替换进契约或卡的文字。
