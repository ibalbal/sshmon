P0 无。静态审查 `379cf96d`，未修改文件、未运行测试。
P1 `daemon_startup.go:40,48,155`、`state_lock.go:46-48`：同意 Claude。可选 Context 加回退违反纪律，且被长期保存在 `d.cfg`。
P1 改为 `NewDaemon(ctx, cfg)`，仅向等锁传递，迁移全部 60 个实际调用点。`mobile/mesh_engine.go:107,152,185` 可直接透传已有 ctx。
P1 `main.go:194-201`：Start 真失败后，若 Close 期间才收到信号，也会吞掉启动错误并返回 0。应保留真实错误，统一收尾。
P2 `main.go:128,183-192`：注册前仍可能默认终止，但尚无资源。注册后等锁前、等锁中可取消，持锁构造完成后可直接 Close。
P2 `main.go:194-221`：Start 中信号会保留至返回后处理，运行中正常 Close。exitWithParent、ShutdownCh、BinaryReplaced 退出 76 均未破坏。
P2 `state_lock.go:57-104`：未见 fd、计时器泄漏或数据竞态。Go 1.25 下 drain 多余，可直接 select `time.After`。取消与有限等待到期同时发生仍可能返回 75。
P2 `single_instance_test.go:60-75,131-132`：20ms 轮询只能证明发布后退出，不能确保命中 Start 返回前的旧窗口，需同步屏障。
P2 `single_instance_test.go:159-181,193`：持锁者持续占锁，观察 waiter 打开锁文件后发信号，行为断言可靠，但不能证明已进入重试循环。
P2 `state_lock_test.go:137-158`：started 在调用前关闭，另等 150ms 仍靠调度碰运气，建议用 `synctest.Wait()` 确认阻塞。
REJECT