P1-03j 已完成并接回 5c-2，工作区改动已保留，未提交。

- 四项维护操作统一由 Go planner 分派。真实夹具验证了 OpenSSH 终端、连接测试、公钥部署和转发共用一次口令认证。新部署的密钥独立登录成功，master 退出后转发状态变为已停止。
- 原生 Mesh 通过双 netd 夹具验证了探测、数据转发、删除规则和空同步撤销。macOS 检查器按 `meshPeer` 置灰部署公钥，并显示原因。
- 信任重置改为 `trust.reset(target:)`。私有子网夹具中，重置后再次连接会重新提示同一指纹。指定旧符号扫描零命中。

Go 全量、SwiftPM 497 项、macOS 352 项复跑、Apple 标准和 Go 行数门禁均通过。macOS 首轮 SIGKILL 恢复用例收到一次取消错误，完整复跑通过。`test-all.sh` 仍停在已知的 iOS `NewSessionSheet.onConnected` 门禁，独立 iOS 构建仍报告 5d 的旧桥接符号缺失。

[3j 交付记录](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-03.progress.md:1313) · [测试日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03j-test.log) · [端到端日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03j-e2e.log)