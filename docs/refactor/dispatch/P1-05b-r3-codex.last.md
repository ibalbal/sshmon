已完成 P1-05 的 5b-r3，未提交。netd 保活复用 ensure 的具体报错，新 epoch 刷新成功后只清除生命周期错误。macOS 重连入口统一使用 `reconnectAction`，健康终端和首次连接中的终端均禁用重连。附着循环按事件等待恢复并显式关闭无 PTY ID 的前任句柄。每次附着都会更新 `generation`，旧 shell 迟到的目录结果不会发布。

- Swift 包 490 项、macOS App 341 项，均为 0 失败，各有 1 项既有跳过。附着测试 12 项全过。
- `AirTTYNetdKillTests` 单独复跑通过。本机托管 PTY 和回环 SSH 终端都自动恢复并保留旧输出。
- Apple 与 Go 门禁通过，指定扫描零命中。`test-all.sh` 仍停在已知的 iOS `onConnected` 门禁，本步未单独执行 iOS 构建。
- 旧 SFTP 用例的偶发失败在独立复跑和最终全量中均通过，时间戳精度差异已补记到 BACKLOG。

[变更与自查](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-05.progress.md:420) · [验收日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-05b-r3-test.log)