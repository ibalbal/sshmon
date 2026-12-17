已完成。账号推进后，Go 关闭旧代全部 provider 流并取消待处理提示，Swift 自动重连并重新登记。已删除 MAS 启动等待机制。

| 定向验证 | 结果 |
|---|---|
| Go 1.25 `-race` | RED → GREEN |
| Swift | 14/14 |
| MAS 真实回环 SSH | **8/8**，仅运行一次 |

证据已追加至 [「账号代次与 provider」](docs/refactor/phase-2-evidence/p2-09-pull-fix1-swift.md)。未运行 Git、test-all，未提交。