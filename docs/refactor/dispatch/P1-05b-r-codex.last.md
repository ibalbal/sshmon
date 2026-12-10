已完成 P1-05 的 5b-r。macOS 终端在 netd 通道断开后会等待服务恢复并自动续接。续上同一会话时按序写出排队输入，原会话已结束时保留终端历史、新开会话并显示提示。「立即重连」的失败会显示在现有终端提示中。改动留在工作区。

真实 `kill -9` 宿主测试通过。netd 被自动拉起，本机和回环 SSH 终端均自动新开。本机终端丢弃了 39 字节排队输入并显示提示。隔离环境没有可用的 Mesh 对端，同会话续接与输入重放由 socketpair 和 App 测试验证。

Swift 包 477 项、macOS App 341 项，最终均为 **0 失败、1 项既有跳过**。Apple 与 Go 门禁通过。`test-all.sh` 仍停在已知的 iOS `onConnected` 未接线门禁。单独的 iOS 构建在 Swift 编译阶段报缺少 5d 待迁移的 `SMMobile_*` 符号。

[5b-r 进度](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-05.progress.md) · [测试日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-05b-r-test.log) · [端到端记录](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-05b-r-netd-kill.md)