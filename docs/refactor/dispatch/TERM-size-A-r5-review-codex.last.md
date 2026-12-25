**APPROVE**。本次增量核查未发现新的 P0/P1、死锁或生命周期回归。

- `session.go:166–190`：先发布退出状态再关闭句柄，消除 Resize 误判窗口；`Terminate` 仍正确跳过已回收进程。
- `attach.go:183–199`：锁内重新校验关闭状态，保留在线错误拒绝语义，自然退出可继续附着。
- `runAttachmentPump` / `streamHostedPTY`：缓冲输出先于退出帧交付，OpenSSH `ClassifyExit` 链路保留。
- `size_test.go`：通道同步与 `sizeMu` 串行化一致，新增回归测试覆盖尺寸、代际、缓冲输出及退出码 255。

仅做只读静态核查，未运行测试，未修改文件。