**审查结论：REJECT。P0 无，6 项 P1 阻断。**

### P1 · 必须修复

1. **静默冷恢复漏发尺寸**。`mesh/ptyhost/attach.go:267`、`size.go:136–143`、`pump.go:111–125`。新附着直接确认当前 revision。断开期间发生 resize，续接时 `cursor == totalBytes`，没有后续输出就永远收不到当前尺寸。旁观附着、PEER_PTY 跨 leg 重附着同样受影响。报告以无输出退出为由保留此逻辑，属于迁就旧测试。
2. **SSH 重连覆盖较新的 resize**。`mesh/connsvc/stream_pty_ssh_open.go:261–264`、`stream_pty_reconnect.go:185–196`。重连读取旧意图 A，另一线程提交 B 成功，重连随后调用 `CommitSize(A)`，将 PTY 和意图一起回滚。`sizeMu` 未覆盖意图读取与 leg 安装。
3. **SSH 新旧 leg 的 applied 串用**。`stream_pty_ssh_open.go:261–262`、`stream_pty_reconnect.go:186–196,330`。断线未清旧 applied，新 leg 先可见再设置 applied。并发 resize 可按旧 leg 的值错误去重，或成功发送后被重连线程覆盖 applied，导致发布错误尺寸。
4. **控制权移交后旧意图仍可提交**。`mesh/ptyhost/attach.go:117–122`、`attach_input.go:124–132`、`arbitration.go:238–264`、`pump.go:41–49`。权限判断与提交分离，旧 controller 可在新 controller 认领并完成 resize 后恢复执行，覆盖新尺寸。延迟刷新也能覆盖同一附着更新的意图。
5. **SSH 提前发布尚未启动的 shell**。`stream_pty_ssh_open.go:253–275`、`stream_pty_reconnect.go:162–167`。`ReplaceShell` 已递增代次，`h.leg` 已允许写入，随后才启动 shell。启动失败会留下虚假换代，且此前接受的输入可能丢失。保留已成功申请的尺寸本身可以解释，提前开放写入不可接受。
6. **SSH 启动丢失取消保护**。`mesh/connsvc/stream_pty.go:36–37,65–76`、`mesh/sshcore/interactive.go:262–284`。拆出 `leg.start` 后，关闭 session 的 `AfterFunc` 已停止。远端卡在 `Setenv`、`Shell` 或 `Start` 时，前后检查 ctx 无法中断阻塞调用，首连和重连都可能挂住。

### P2 · 设计与测试

- `stream_pty_ssh_open.go:100,135–147`、`stream_pty.go:90`、`ptyhost/create.go:81–93`：SSH 首连仍允许一列，且 starter 忽略归一化参数，可能实际申请一列却宣告 80 列。
- `ptyhost/size.go:159–188`、`create.go:89–93`：`AppliedPTYSize` 可选断言加请求值回退属于白名单绕行。Windows 截断逻辑基本正确，但平台换算还会误用于 Windows 上的 SSH 句柄。应由具体句柄负责实际尺寸。
- `ptyhost/generation_test.go:134–144,176–177`、`connsvc/stream_pty_ssh_test.go:434,479–485`：跳过尺寸帧放宽了帧序断言，可能掩盖重复或错误宣告。缺静默头部续接、跨 leg、并发接管、握手 resize、启动失败及发送失败重试的确定性测试。
- `ptyhost/size_test.go:292–395`：溢出实测始终为 80×24，未证明重置点与当前尺寸不同时选择正确。报告两份门禁均为 PARTIAL，且列出的 race 包缺 `proto`。

**其余判断**：未发现明确的 `sizeMu → s.mu` 反向锁环。普通回放切分、同偏移覆盖、尺寸先于代次、溢出恢复顺序及环形淘汰逻辑合理。保留 19 份 golden、暂不改白名单外 `WIRE.md` 可接受。不以逐字节产生时尺寸为验收要求。

仅静态只读审查，未改文件、未运行测试。