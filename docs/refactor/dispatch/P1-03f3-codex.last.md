3f3 已完成，未提交。五种结构化拒绝原因已贯通 HTTP 错误体和 SSE `failed`。PTY、monitor、SFTP 均通过了撤权后 3 秒内断流的断言，同一 QUIC 连接上的另一条授权流继续工作。

签名票据和签发逻辑已恢复原状。授权到期时间取自现有 `/api/v1/shares`。缺少可信记录时省略时间，固定 QUIC 错误码仍能传递原因。

最终全仓 race、连接层与 netd 三轮 race、三平台 vet、iOS 构建和两项门禁均通过。早期两项 Broker 偶发失败已记录。跨账户设备缺少逐设备吊销信令的限制也已写入结果。

[3f3 交付记录](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-03.progress.md:1004) · [race 日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03f3-race.log:153)