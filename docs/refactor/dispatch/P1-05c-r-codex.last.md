P1-05 5c-r 已完成，五项欠账已标为完成，变更留在工作区。

SSHCore 与 ControlMaster 共用进程内 HMAC 密钥，netd 关闭后停止登记后台工作。macOS 单次唤醒经原有连接接口分发，测试确认 SSH Lifecycle 和 Mesh 发现各执行一次。shell 注入改由首块输出触发，识别其中的 OSC 133 A/B，并按会话身份作废旧 shell 的启动写入。SFTP 从 32 KiB 增至 2 MiB 用了 6 轮 RTT，共 63 个响应。

- Go 全量通过，mobile 和 netd 最终各通过 20 轮 race。首轮的 M5 LRU 失败已在未修改的基线复现并记录。
- Swift 包 493 项、macOS App 346 项，均为 0 失败，各有 1 项既有条件跳过。Swift 首轮的 Darwin 采样阈值失败在最终全量复跑中通过。
- Agent 探测连续 50 次通过。两个独立 `AirTTYNetdKillTests` 用例通过。四流 E2E 的 TCP 拨号、口令认证和 SSE 提示各发生一次。
- Apple 和 Go 行数门禁通过，三条指定扫描零命中。`test-all.sh` 停在已知的 iOS `NewSessionSheet.onConnected` 门禁。

[进度与调用路径](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-05.progress.md:592) · [验收日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-05c-r-test.log) · [BACKLOG](/Users/y/data/ios/sshmon/docs/refactor/BACKLOG.md:39)