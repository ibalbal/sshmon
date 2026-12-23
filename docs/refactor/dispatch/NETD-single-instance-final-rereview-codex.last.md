**REJECT** — 原 9 项中 8 项修好，另发现 1 个新增 P1。

以下 `Lifecycle`、`Notices` 分别指 `MeshDaemonController+NetdLifecycle.swift`、`MeshDaemonController+NetdNotices.swift`。

| 原问题 | 修好 | 源码依据 |
|---|---|---|
| P0-1 覆盖目录误启 launchd | 是 | `Lifecycle:178–200`、`AirTTYDataPaths.swift:77,101–107` |
| P0-2 误杀未经确认的会话 | 是 | `host.go:256–273`、`create.go:188–209`、`control_restart.go:29–37` |
| P0-3 批准后交接丢失会话 | 是 | `Lifecycle:35–45,207–221`、`Notices:23–24`、`ApplicationDelegate.swift:336–373` |
| P1-4 等锁期间漏检升级 | 是 | `main.go:159–175`、`daemon_startup.go:46–50` |
| P1-5 启动失败后不重启 | 是 | `create.go:67–71,90–101`、`host.go:119–127`、`daemon_restart.go:148–150` |
| P1-6 安装未完成就退出 | 否 | `daemon_restart.go:69–76,102–117` |
| P1-7 注册失败静默降级 | 是 | `DaemonLaunchAgentController.swift:150–168`、`Lifecycle:185–200`、`Notices:92–94` |
| P1-8 批准横幅遮挡升级提示 | 是 | `Notices:10–14`、`NetdNoticeCallout.swift:16–27` |
| 删除 `--watch-ppid` | 是 | `main.go:124–142,183–189`，两个 `ppid_*.go` 均已删除 |

**P1-6 残留：** 两次稳定检查已实现，但 `Perm()&0111 != 0` 不能证明当前用户可执行。例如 root 所有的 `0744` 文件，普通用户无法执行，仍会触发退出 76。

**新增 P1：** `MeshDaemonModels.swift:35–44,135` 将 `sessions` 定义为必填。旧版 netd 返回仅含 `reason/liveSessions` 的 pendingRestart 时，整个状态解码失败。`MeshIPCClient.swift:249–254`、`Lifecycle:52–64,82–92` 无法将该错误转入旧版升级提示。升级期间会失去正常状态读取。

**新增 P0：** 未发现。`main.go:138–143` 的测试路径守卫有效。
**打补丁式写法：** 未发现明显特例补丁。原子封口、预约释放通知和横幅归属均已结构化。以上为指定源码的静态只读复审。