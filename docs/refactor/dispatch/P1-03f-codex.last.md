P1-03 的 3f 已完成，工作区未提交。

- 删除旧 `/v1/ssh/*` 路由、SSH 适配层和 `direct-dial --target`。netd 启动时直接持有连接服务，OpenSSH 辅助回连只走 Q31 会话令牌。
- 连接偏好已迁入 `conn_preferences.json`。iOS/MAS 保存偏好无需启动 Mesh，netd 订阅绕过设置的变化。偏好存储初始化失败会明确报错。
- ControlPath 凭据摘要已改用 HMAC-SHA256。ForwardManager 缺少重连策略会在构造时立即报错。系统网络配置门禁覆盖整个 `mesh/`，无需例外。

全仓 race 的 31 个测试包、connsvc/mobile 五轮 race、三平台 vet、iOS 构建、Darwin c-archive 和两项门禁均通过。旧符号在 Go 源码和测试中零命中，四处历史说明仍见 `WIRE.md`。

Swift 调用点已逐项列出，迁移由 P1-05 承接。 [3f 交付记录](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-03.progress.md:738) · [完整 race 日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03f-race.log)