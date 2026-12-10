5c-2 的 macOS 控制面迁移已落地。测试连接、密钥生成和部署、转发、信任重置、偏好及 Bot 执行均已接入连接服务。已删除 App 侧旧引擎选择和 TUN 绕过计算，指定符号扫描零命中。改动留在工作区，未提交。

Go 全量通过，LRU race 测试连续通过 100 次，Darwin 采样测试连续通过 50 次。Swift 包 497 项、macOS App 351 项，均为零失败，各有 1 项既有条件跳过。真实 netd 验证了公钥部署后仅凭新密钥登录、经转发传输 256 字节，以及全局绕过偏好写入读回。`test-all.sh` 停在既有的 iOS `onConnected` 门禁。[验收日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-05c2-test.log)

**还有两项需要扩展 Go 接口范围。** `syncForwards` 暂不支持原生 Mesh 对端，信任接口也未向 App 提供跳板或子网私有地址对应的信任名。这两种场景会显示明确错误，尚未完成验收。[进度及四张截图](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-05.progress.md:689)