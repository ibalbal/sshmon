P1-03 3f4 已完成。根因是旧版拒绝 `PEER_PTY` 后关闭整条 QUIC 连接。下一条持有效 GrantTicket 的 `PEER_METRICS` 若恰好复用该连接，就会收到上一条流触发的 `0x1401 unauthorized caller`。

3f3 已将拒绝限制在单条流。3f4 进一步让入站处理器只接收当前流和已验证的对端身份，从接口上隔离连接级关闭。确定性回归确认 `/api/v1/shares` 响应仍被阻塞时，同一连接上的两条指标流都能打开并收到数据。

- 历史版本误拒 **4/50（8%）**，3f3 基线和 3f4 各 **0/50**。
- 确定性回归回放旧行为时 **5/5 失败**，3f4 **10/10 通过**。
- 全量 race 连续三轮通过。`go vet`、文件大小和接线门禁均通过。`daemon.go` 仍适用既有文件大小例外。

BACKLOG 中的误拒条目已关闭。M5 LRU 与 Agent Broker 分页偶发失败均为独立问题，继续留在 BACKLOG。改动留在工作区，未提交。

[3f4 交付记录](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-03.progress.md:1070) · [完整 race 日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03f4-race.log)