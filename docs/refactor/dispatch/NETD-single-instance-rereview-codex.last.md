**REJECT**。上一轮第 1、7 条基本关闭，第 4 条仍有缺口，且无法保证绝不误杀。

1. **P0｜核实身份与发信号之间仍有窗口。**  
   `NetdLockHolder.swift:43–46`、`MeshDaemonController+DaemonProcess.swift:286–299,325–327,368–376`  
   反例：核实通过后 netd 退出，PID 被其他进程复用，随后调用 `target.stop`。外部进程仅凭 PID 构造 handle。限定范围内看不到 `stop` 的实现，无法确认最终发信号时存在身份保障。

2. **P0｜「本 App 拉起」不能证明当前进程仍是 netd。**  
   `NetdLockHolder.swift:43–44`、`MeshDaemonController+DaemonProcess.swift:325–327`、`NETD-single-instance.result.md:279,302–303`  
   反例：子进程 exec 成其他程序，PID 不变且仍在运行，照样通过核实。返工测试中的 perl → nc 正好证明这个判定允许非 netd 进程成为停止目标。

3. **P1｜上一轮第 4 条未完全关闭。**  
   `MeshDaemonController+LockHolder.swift:64–65,167–180`、`MeshDaemonController+DaemonProcess.swift:143–155`  
   反例：协商器已缓存 `upgradeRequired`，旧实例在下一次 ensure 前退出。此时 `.none` 直接拉起，绕过唯一的 `renegotiateControl`，新实例可能继续被缓存拒绝。

4. **P1｜两次拉起耗尽后仍可能停掉持锁者。**  
   `MeshDaemonController+LockHolder.swift:34–47,92–94,159–161`  
   反例：连续两次退出 75，第三轮发现旧构建，先停掉它，再发现拉起额度耗尽，直接失败，最终没有服务。

5. **P2｜App 试锁会干扰真实启动，但单次 ensure 不会无限循环。**  
   `NetdLockHolder.swift:32–37`、`state_lock.go:35–40`、`MeshDaemonController+LockHolder.swift:40–54`  
   反例：netd 恰在 App 持有试锁时抢锁，退出 75，随后 App 关闭或拉起失败，两边都没有留下服务。

6. **P1｜受限路径仍存在停止后无法恢复的入口。**  
   `MeshDaemonController+DaemonProcess.swift:63–67,254–275`  
   反例：`autoLaunch=false` 或非进程内 MAS 调用 bridge upgrade，先停止持锁者，随后只能 attach，无法自行恢复。普通 ensure 分流本身未见退化。

**上一轮第 1、7 条**分别由重新判定持锁者（`+LockHolder.swift:53–54`）和回退前检查（`+DaemonProcess.swift:123`）关闭；结果文件所列测试未明确覆盖第 7 条的 LaunchAgent 回退时序。仅做限定范围静态复审。