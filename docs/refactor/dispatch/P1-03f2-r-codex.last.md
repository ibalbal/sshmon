P1-03 的 3f2 返工已完成，改动留在工作区，未提交。

- **撤权**：netd hook 统一将授权拒绝映射为不可重试的 `policyDenied`。恢复 monitor 的严格断言，并为 PTY 新增同等覆盖。两种流在撤权后都须于 3 秒内到达 EOF，SSE 依次发布 `failed(policyDenied)` 和 `closed`。
- **原生 SFTP**：`/v1/conn/stream/sftp` 已接入 `PEER_SFTP`，沿用 netd 的热迁移和续连能力。端到端测试覆盖共享权限、二进制文件操作、写半关闭，以及 QUIC 掉线后继续使用已打开的文件句柄。

最终全仓 race、三轮 connsvc/netd race、三轮完整 E2E、跨平台 vet、iOS 构建和门禁均通过。已知 M5 LRU 测试早期复现了偶发失败，最终复跑通过，失败记录已保留。

[返工结果与自查](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-03.progress.md:945) · [race 日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03f2-r-race.log)