**结论：APPROVE。P0 无，P1 无，仍有 1 项 P2。**

- **P1-4 已关闭。** `mesh/ptyhost/size.go:207–217,289–305`：延迟意图独立递增，控制者刷新不会覆盖挂起尺寸。`size_test.go:1025–1109` 已覆盖回归场景。
- **P2-1 已关闭。** `mesh/connsvc/stream_pty_ssh_test.go:227–229,698–704`：严格校验下一帧为 `outputGeneration`，拒绝重复尺寸宣告。
- **P2-2 尚未完全关闭。** `mesh/ptyhost/attach.go:165–167`、`size_test.go:934–939,973–980`：钩子无数据竞态，但信号发生在实际加锁之前，恢复 goroutine 仍可能在发信号后被抢占，旧实现仍有机会通过测试。

未发现新增 P0/P1。仅静态只读复审，未运行测试、未修改文件。