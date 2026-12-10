P1-03g 已交付，任务状态已更新为待审查。旧 PTY 兼容分支和一次性数据迁移已删除，SSE 已支持 epoch、快照边界与补发。两个长文件已按职责拆分，七个 E2E 场景脚本已就绪。改动保存在工作区，未提交。[交付结果](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-03.result.md)

全量 race 的 32 个测试包、定向三轮、三平台 vet、iOS Go 构建和 Darwin C archive 均通过。旧 `/v1/ssh` 票据、桥接和提示路由零命中。本机自检通过 SSHCore 与真实 `/usr/bin/ssh` 两条路径。[race 日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03g-race.log) · [E2E 日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03g-e2e-selftest.log)

端口转发纯拆分保留了三个原有的超 80 行函数。全仓 gofmt 仍报告两处基线格式差异，本机没有 `shellcheck`。Swift 迁移交 P1-05，五个真实网络场景交 P1-07，Windows 的旧接口调用已登记到 BACKLOG。[验收记录](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03g-checks.log) · [BACKLOG](/Users/y/data/ios/sshmon/docs/refactor/BACKLOG.md)