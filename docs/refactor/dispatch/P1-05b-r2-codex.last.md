已完成 P1-05 的 5b-r2，未提交。终端附着与续接循环已迁入 `SSHMonCore`，macOS 驱动消费附着事件并继续观察 SSHCore 会话状态。SSE 现在用 `AirTTY-Event-Epoch` 判定链路恢复。本地 socket 被拒会以 `daemonRejected` 结束终端并显示原因。守护进程启动失败会显示现有错误横幅，每个新 epoch 触发一次刷新。

Go 全量、Swift 包 489 项、macOS App 338 项及行数门禁均通过。Swift 和 macOS 各有 1 项既有跳过，旧符号扫描零命中。真实 SIGKILL 后，两条终端都自动新开 shell 并保留旧输出，本机托管终端丢弃了排队的 39 字节并显示提示。

`test-all.sh` 仍停在已知的 iOS `NewSessionSheet.onConnected` 门禁。单独构建确认共享核心支持 iOS 17，iOS App 仍缺少由 5d 处理的旧桥接符号。健康终端上的「重新连接」现在调用现有服务接口，该接口只唤醒 SSHCore 重连退避，健康连接不会立即重建。

[进度与自查](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-05.progress.md:323) · [测试日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-05b-r2-test.log) · [SIGKILL 复现与结果](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-05b-r2-netd-kill.md)