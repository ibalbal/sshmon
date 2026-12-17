检查点 4 Swift 部分已完成。[查看报告](docs/refactor/phase-2-evidence/p2-09-r12-rw1-R2W-cp4.md)

修复了服务器替换 Ed25519、Secure Enclave 密钥后旧授权仍可借用的问题，完成删除审计、C.1 并发及跨 epoch 验证，并修正 MAS 测试轨道条件。

| 验证 | 结果 |
|---|---|
| SSHMonKit | 791/791 |
| macOS direct 定向 | 42/42 |
| macOS MAS 定向 | 23/23 |
| iOS runner | 62/62 |
| iOS 真实 cbridge | PASS |
| Apple Standards、未接线检查 | PASS |

Secure Enclave 测试使用软件 P-256 provider，未操作真实硬件。

未修改 Go 端，未提交。已停止，等待主代理运行双轨全量门禁及正式复审。