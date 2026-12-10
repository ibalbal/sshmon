P1-03 的 3d 返工已完成，R1–R5 均通过验收。辅助令牌随 ssh 进程回收，托管 PTY detach 时发出 `closed`，续连后提示归属新会话。Master 协调已集中到 `openssh`，实测不同身份文件使用独立连接，同一目标重复启动会复用 master。

信任文件在取得 master 启动槽后按目标和每一跳分别选择。测试确认 App 条目冲突时返回 `hostKeyChanged`，内部路由也只对两个精确路径豁免控制令牌。

全量 race、connsvc 五轮 race、三平台 vet、iOS arm64 构建和两项门禁全部通过。改动留在工作区。

[返工记录与自查](/Users/y/data/ios/sshmon/docs/refactor/cards/P1-03.progress.md:583) · [race 原始日志](/Users/y/data/ios/sshmon/docs/refactor/phase-1-evidence/p1-03d-r-race.log)