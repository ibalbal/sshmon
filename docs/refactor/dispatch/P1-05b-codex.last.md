P1-05 5b 的 macOS 迁移已落地。直装版终端和分屏共用一个 `ConnectionClient`，通过 `PTYHandle` 处理输出、输入、resize 和托管会话续接。重连由 Go 管理，终端模型已接入实际路由、RTT、输入排队与丢弃通知，以及结构化终态。旧引擎梯子、探活、心跳和 `attach-pty` 已删除。

macOS App 333 项、Swift 包 472 项均为零失败，各跳过 1 项。Apple 标准检查和 MAS 构建通过。MAS 终端待 5d 接入 `CBridgeTransport`。

全量验收仍受 iOS 遗留的 `onConnected` 未接线钩子阻断，`test-all.sh` 在第一阶段退出。单独运行的 iOS 构建也确认旧 C 符号仍待 5d 迁移。四个受保护文件已核对哈希，未提交。

[5b 进度与文件清单](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-05.progress.md:155) · [测试日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-05b-test.log)