已完成 P1-03 3f2 的旧桥接删除。五条 `/v1/bridge/*` 路由、配套 CLI 子命令和旧控制 socket 拨号回退均已移除，指定源码扫描零命中。`stream-metrics --local` 保留原有 SM2 格式，新增了回归测试。未修改 Swift，未提交。

最终全仓 race 通过 31 个包，connsvc 和 netd 三轮 race 均通过。三平台 vet、iOS 交叉构建及两项门禁也通过。

两处缺口已记入 BACKLOG。现有连接服务缺少无 sshd 的原生对端 SFTP 入口，半关闭测试覆盖现有 HOST_SSH 路径。共享撤权后指标停止且新票据被拒，但现有 HTTP monitor 流在三秒内未结束。

[3f2 结果与 Swift 影响清单](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-03.progress.md:862) · [完整 race 日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03f2-race.log)