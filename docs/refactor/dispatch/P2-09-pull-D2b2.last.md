D2b-2 已执行并停止。[查看报告](docs/refactor/phase-2-evidence/p2-09-pull-D2b2.md)

- 协议、WIRE、golden、mobile 和 e2e 迁移完成，12 项定向测试全部通过。
- `go vet`、全量 race、selftest 均未通过，失败涉及 D3 和越界 CLI 版本断言。
- 旧授权协议符号已清零，`DialCredentials` 仍有 D3 依赖。
- **D3 存在 OpenSSH PTY 延迟 stderr 泄露测试金丝雀的回归。**

未运行 git，未修改 D3 文件。