**REJECT（0 P0，1 P1）**
- P1 `DemoTerminalPTYTransportTests.swift:254` 仍调用 `core.close()`，导致 macOS 测试目标编译失败，契约测试无法运行。改用 `core.close(expecting: target.identity)`。
- Core 已删除公开无参入口，未发现生产调用绕过校验，身份变化时返回 `.targetChanged` 且不发关闭帧。
- Mac / iOS 驱动契约及测试替身签名均已对齐，未发现其他 P0 / P1。