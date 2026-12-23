**REJECT。上轮 P0 已关闭，6 个 P1 中 5 个已关闭，仍有以下 3 个 P1。**
- **P1** `AirTTYLocalPTYSessionController.swift:320,128–143` 核对列表暂未命中就解除不确定状态；若原命令随后执行完毕，重试会删除其退出记录并重复执行。
- **P1** `LocalPTYSession.swift:263,390–399` 对照表第 7 行不成立。窗口调整不会触发 `sizeChanged`，重开仍用旧尺寸，所列测试也未断言尺寸（`TerminalSessionRework1Tests.swift:395`）。
- **P1** `AirTTYLocalPTYLaunchClientTests.swift:187–196`（App 测试）MAS 强制替换启动器，记录数组为空却直接访问下标，必然崩溃（`LocalPTYSession.swift:80–83`），阻断双轨验收。
- 只读静态复审，未运行测试。