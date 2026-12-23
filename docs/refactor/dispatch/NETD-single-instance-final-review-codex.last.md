**REJECT**

发现 3 个 P0，不能接受 Claude 的 APPROVE 结论。以下 `Lifecycle.swift` 指 `MeshDaemonController+NetdLifecycle.swift`。

| 分级 | 文件:行 | 反例 |
|---|---|---|
| **P0** | `DaemonLaunchAgentController.swift:54–57,148–149`；`AirTTYDataPaths.swift:99–105`；`com.airtty.netd.plist:9–14`；`main.go:134–144` | 测试设置覆盖目录后，`serves()` 比较的双方都来自 `current()`，仍可返回 true。若打包了 plist 且允许自动启动，测试就能启动真实 LaunchAgent，Go 按用户默认目录运行。生产环境设置覆盖变量也会造成 App 与 netd 路径分裂。 |
| **P0** | `Lifecycle.swift:141–158`；`NetdNotice.swift:26,64–73` | 确认校验发生在进入独占操作之前。确认时 1 个会话，执行前新增第 2 个，仍可执行 `-k`。即使数量相同，实例或会话已换也无法识别，可能误杀未经确认的会话。 |
| **P0** | `Lifecycle.swift:189–195,214–220,228–240`；`state_lock.go:64–72` | 未批准时已有随 App 子进程和活跃会话，随后用户批准，下次 ensure 切到托管。launchd 实例一直等锁，hello 却复用了原子进程。App 正常退出仍关闭其管道，用户以为已经托管的会话被结束。 |
| **P1** | `daemon_startup.go:46–54`；`daemon.go:378–381`；`daemon_restart.go:64–68` | launchd 启动旧程序后无限等锁，期间 App 完成升级。拿锁后才记录磁盘上的新程序指纹，旧进程会把新文件当作自身基准，永久漏掉这次升级。 |
| **P1** | `daemon_restart.go:87–111`；`ptyhost/create.go:67–85,92–103`；`host.go:115–124` | 检测替换时只有一个在建会话，随后启动失败或授权失效。预约释放没有触发会话数变化，pending 又停止检测，空闲后仍不重启。交付说明已承认其中一种情况。 |
| **P1** | `daemon_restart.go:87–97`；`com.airtty.netd.plist:19–23` | 分步安装或 Xcode 重建时，只要中间文件的元数据变化就可能退出 76，新文件尚不可执行，服务中断。没有验证安装完成；单次 touch 符合契约，稳定文件本身不会造成持续 76 循环。 |
| **P1** | `DaemonLaunchAgentController.swift:170–181`；`Lifecycle.swift:214–223` | 注册抛错且状态仍为 `.notRegistered`，错误只留在 `lastError`，静默降级随 App。用户无法得知后台保留能力已经失效。 |
| **P1** | `Lifecycle.swift:17–20,101–104,218–220` | 等待后台批准时，`needsBackgroundApproval` 始终遮住真实的 `pendingRestart`，即使已有待升级会话也看不到升级提示和立即重启入口。 |
| **P2** | `daemon_restart.go:91–94` | 文件消失后原 inode 原样移回，指纹不变，检测器没有记录消失事件，违反 F.2 明确规定的重新出现也算替换。 |
| **P2** | `NetdChildSpawner.swift:19–26`；`main.go:166–175` | 建管道和设置 CLOEXEC 分两步；并发启动其他可继承描述符的进程可能泄漏写端，App 崩溃后 EOF 被延迟。正常无泄漏路径可以退出。 |
| **P2** | `main.go:125,170–185` | 旧 `--watch-ppid` 与新 stdin 监视器仍可同时启用，保留了两套父进程生命周期判断。 |

**核实通过**：`host.go:252–259` 与 `create.go:92–103,186–210` 使用同一把锁，预约转正式会话也在锁内完成，未发现封住后仍能新建会话的竞态。MAS 分支未发现拉起路径，指定 App 代码未见直接发信号。

本次仅静态只读审查，未运行 Git、测试或访问真实数据。指定范围内未见其他 Swift `FileManager` 默认路径旁路，无法据此证明全仓库不存在。