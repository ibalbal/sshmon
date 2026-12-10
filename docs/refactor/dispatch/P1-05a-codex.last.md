P1-05 的 5a 已实现，TASKS 已标记 🔍 待审查。统一 Swift 客户端、PTY 重连续接输入队列、SSE 状态库和 Mesh 共用 HTTP 层均已落地。

- macOS 包构建、iOS `SSHMonCore` 交叉编译和接线门禁通过。
- 默认 Swift 测试构建器停在规划阶段。改用 `--build-system native` 后，462 项通过、0 项失败，1 项既有签名测试因缺少 `SSHMonAskpass` 跳过。真实 netd 的 plan、PTY 写入读回与关闭、exec 均通过。
- Apple 标准门禁的 Swift 行数检查通过。全脚本仍因四处可在 HEAD 复现的历史文档地址扫描误报退出 1，已记入 BACKLOG。

[5a 交付记录](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-05.progress.md) · [完整 Swift 测试日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-05a-swift-test.log) · [任务总表](/Users/y/data/ios/sshmon/docs/refactor/TASKS.md:36)