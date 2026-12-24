P0 无。仅静态审查指定 diff，未运行测试。
P1 `mobile/mesh_engine.go:173-188`、`manager.go:52`：LockWait=0 不会提前结束重试，但请求超时可在旧 daemon 已关闭、新凭据已落盘后取消首次取锁，留下新 bundle 与空 daemon。重启进入提交阶段后应脱离请求取消。
P2 `daemon_startup.go:47-51`、`state_lock.go:91-95`、`state_lock_test.go:144-162`：ctx 参数化、计时器简化、synctest 同步均已落实。
P2 `main.go:192-226,271-278`：启动错误保留，正常退出 0，替换退出 76，Close 错误优先于 76、低于启动错误。构造成功后无漏关。
P2 `control.go:112-113`、`daemon.go:417-463`：控制接口关停仍会调用两次 Close，已有 closeOnce 保证只清理一次，当前 Close 恒返回 nil，非新增问题。
REJECT