P1-05 5c-1 已完成，待审查。SFTP、监控和 exec 已统一到 `ConnectionService` 句柄，并与 macOS 终端共用唯一的 `AirTTYTarget` 构造。指定旧符号扫描零命中。

- Swift 包 492 项、macOS App 343 项，均为 0 失败，各有 1 项按既有条件跳过。
- SFTP 续传连续通过 20 轮，共 160 次。真实 netd 完成目录列表和 196,608 字节的上传下载校验，监控成功解析一帧。
- Apple 门禁通过。`test-all.sh` 停在已知的 iOS `onConnected` 门禁。独立 Go 行数门禁报出 P1-03h 缩短 `pool.go` 后的白名单差异。iOS 构建缺失的 5d 符号已记入结果。

[执行结果](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-05.result.md) · [进度记录](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-05.progress.md) · [验收日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-05c1-test.log)