P1-03i 的 Go 与 Swift 实现已完成，改动留在工作区。SSH 引擎默认自动，可按主机强制选择。强制选择失败时直接返回结构化原因。`engine-options` 的 HTTP 测试验证了 DNS 和 SSH 拨号均为 0。

真实 netd 验收通过。普通主机自动选 `sshcore`，加入 GSSAPI 后自动选 `openssh` 并返回 `gssapi`。此时强制 `sshcore` 返回 `opensshRequired`。强制 `openssh` 的 PTY 完成双向读写，路由报告 `engine=openssh`。[端到端日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03i-e2e.log)

Go 全量测试、Swift 全量测试和两项行数门禁通过。Swift 共 498 项，1 项因缺少已构建的 SSHMonAskpass 跳过。旧原因字面量扫描为 0。额外的未接线门禁仍报告 5c-2 的 `NewSessionSheet.onConnected`。[测试日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03i-test.log)

决策矩阵、连接指纹取舍和离线配置边界已写入 [3i 交付记录](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-03.progress.md:1226)。自动审批因可能向外部服务发送仓库内容而拒绝启动 Claude 审查。继续该审查需要你明确授权向 Claude 服务发送相关仓库内容。