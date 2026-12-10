P1-03 的 3e 已完成，派工文件中的全部验收命令通过。

- Mesh 登录和登出都更换了 daemon，三个实例共享同一个 Service、连接池、提示代理、信任库和会话生命周期。原有 SSH 101 流跨两次切换完成主机密钥确认，并读到退出帧。
- 旧 `known_hosts.json` 的指纹通过真实 SSH 握手提升为共享信任库中的公钥条目。
- C 头文件已与 XCFramework 构建脚本同步。Darwin 和 iOS c-archive 均只导出规定的四个符号。全量 race 和 mobile 五轮 race 均通过。

[3e 交付记录](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-03.progress.md:652) · [Race 日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03e-race.log)

Swift 调用点已列入 P1-05 迁移清单。完整 iOS/MAS App 构建和设备运行留待后续验收。本次未提交。