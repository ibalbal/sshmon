P2-11 两阶段实现及定向自测已完成，**全量验收 FAIL**。未提交，HEAD 保持 `6d40fb8`。

已完成统一握手、六项必需能力协商、对端能力缓存、升级错误传递，删除旧版字段推断分支和 CLI 重复请求构造器。CLI 升级退出码采用 `5`。

| 验收项 | 结果 |
|---|---|
| Go / Swift 兼容矩阵 | 10/10 一致 |
| Go race | 870 通过 |
| SSHMonKit | 539 通过，1 跳过 |
| 必跑真实进程用例 | 6/6 通过 |
| iOS 构建及标准检查 | 通过 |

**剩余两处失败**均来自卡片范围外的旧测试夹具，按要求未修改。

- `mesh/e2e_integration_test.go:105` 未发送版本头，收到 HTTP 412。
- `App/Tests/SSHMonAppTests/MeshAppTests.swift:42` 未模拟 hello 和实例响应头。

交付文件已写入仓库，包含逐项删除清单、109 个改动文件、两阶段测试摘要及未完成项。

- [执行结果](docs/refactor/cards/P2-11.result.md)
- [进度与质询](docs/refactor/cards/P2-11.progress.md)
- [最终门禁摘要](.build/test-all/20261212-223538-35816/summary.txt)
- [请求录制](docs/refactor/phase-2-evidence/p2-11-requests.log) · [兼容矩阵](docs/refactor/phase-2-evidence/p2-11-matrix.log) · [对端证据](docs/refactor/phase-2-evidence/p2-11-peer.log)