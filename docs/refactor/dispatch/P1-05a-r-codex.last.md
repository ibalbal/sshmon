已完成 P1-05 的 5a-r。PTY、exec 和 monitor 通过各自的流交付终态。SFTP 回归测试验证了终态先进入 eventHub，随后 fd 才关闭。Swift 已删除 `terminalState(_:)`，SFTP 改为由 SSE 事件或完整快照唤醒。

最终 Go 全量 race、连接套件三轮 race、跨平台 vet、iOS 构建和 E2E 均通过。Swift 共 477 项，0 失败，1 项既有签名测试跳过。

原样 `git grep` 仍命中 SwiftTerm 既有的 `terminalStateInterrogation`。整词检查和 SSHMonKit 工作区扫描均无旧方法命中。首次全量测试发现的 mobile 信令竞态已在 HEAD 基线复现并登记。

[进度与自查](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-05.progress.md:74) · [Go race 日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-05a-r-race.log) · [Swift 测试日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-05a-r-swift-test.log)