P1-03 的 3d 已完成。macOS 实机验证了 OpenSSH 的 PTY、exec、SFTP、monitor、`test` 和 `deploy-key`，以及 PTY 分离续连、askpass、ControlMaster 并发复用与回收。原生 `ProxyCommand` 已接入共享 `conn.NetDialer`，端口转发仍返回 `opensshUnsupported`。

全量 race、connsvc 五轮 race、macOS／Windows／Linux vet 和两项脚本门禁均通过。iOS 纯 Go 交叉构建通过，指定的 iOS vet 因测试二进制要求 CGO 外部链接而未能运行。

**Q14 待 Claude 裁定。** 实测 App 的 known_hosts 有冲突条目时，OpenSSH 仍会接受用户文件中的匹配密钥。新指纹写入 App 文件后，`FileTrustStore` 能立即读取。

[3d 交付记录](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-03.progress.md:470) · [验收日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03d-race.log)