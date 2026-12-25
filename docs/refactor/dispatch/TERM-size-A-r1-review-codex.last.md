**REJECT。未发现 P0，仍有 2 项 P1，P2 未完全收敛。**

### P1 逐项复审
1. ✅ 静默冷恢复：`ptyhost/size.go:147–151`、`pump.go:104–121`，首次宣告已独立于输出。
2. ✅ SSH 重连覆盖 resize：`connsvc/stream_pty_ssh_open.go:244–267`，最新意图读取、同步和安装已串行化。
3. ✅ 新旧 leg 串用：`stream_pty_reconnect.go:229–247`，去重依据当前 leg 的 applied。
4. ❌ **共享写入仍会被延迟刷新覆盖**。`ptyhost/pump.go:41–45`、`size.go:210–226`、`attach_input.go:124–132`。控制者 A 恢复回放期间，共享写入者 B 成功提交 120×35，A 追上后仍以自身旧值 80×24 强制刷新。仅重查 controller 身份不足以保证最新意图。
5. ✅ 未启动 shell 提前发布：`connsvc/stream_pty.go:66–73`，启动成功后才进入换代安装。
6. ✅ 启动取消保护：`stream_pty.go:40–41,66–70`，AfterFunc 已覆盖启动阶段。
7. ❌ **失败路径已修，角色判定仍有竞态**。`ptyhost/attach.go:161–184,272–275`、`attach_leg.go:71–76`。预判控制者后释放 `s.mu`，恢复附着可绕过 `sizeMu` 抢占控制权，导致最终被分配为 observer 的请求已修改实际尺寸。失败握手、提前踢旧 leg 和陈旧 presence 本身已修复。

### P2 与设计
- ✅ `handle.go`、`process_windows.go:323`、`stream_pty.go:88–90`、`process_unix.go:133–146`，Reporter、平台截断、单列归一和刷新顺序基本到位。`appliedPTYSize` 无调用方。
- ⚠️ `stream_pty_ssh_test.go:707–713` 仍允许额外合法尺寸帧，未严格断言预期尺寸及重复宣告。新增测试覆盖明显改善。
- ⚠️ `size.go:44–50` 仍保留可选 Reporter 与请求值回退。`attach.go:153–184` 重复预测角色，属于补丁式双路径。
- 未发现明确的 `sizeMu → s.mu / legMu / ioctlMu / windowsPTYHandle.mu` 反向锁环。

建议统一角色变更与尺寸提交的串行边界，延迟刷新依据最新有效尺寸意图。仅静态只读复审，未运行测试、未修改文件。