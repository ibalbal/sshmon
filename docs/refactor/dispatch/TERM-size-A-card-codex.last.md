**复审结论：REJECT。P0 无，以下均为 P1 阻断项。**

**1. 契约不能保证每个字节按产生时的尺寸解析。**
- **读与提交存在竞态。** `session.go:131-148,195-215` 已读出的旧尺寸字节可能因背压尚未入环，此时 resize 在 `totalBytes` 建边界会误标旧字节。`generation.go:5-10` 有生产者标记，尺寸没有。
- **SSH 无远端确认。** `stream_pty_reconnect.go:167-184` 先写缓存，断线时返回成功，失败重试还可能被去重。`x/crypto/ssh/session.go:250` 的 `window-change` 不请求回复，发送成功无法证明远端已生效。
- **SSH 首连与换代另有窗口。** `stream_pty_ssh_open.go:97-100,134-135,243-255` 握手期间尺寸可变，新 shell 已按旧尺寸启动，补偿 resize 前的输出没有尺寸标记。
- **Windows 实际尺寸失真。** `process_windows.go:118-123,314-319` 将超过 32767 的值截断，`create.go:81-86` 却保存请求值。另契约 `:23` 允许一列，SwiftTerm `Terminal.swift:311,6002` 最少两列。
- **冷恢复缺少同偏移语义。** `TerminalSessionRestoration.swift:339-350,369-394` 只存字节偏移，无法区分该偏移已应用哪次 resize。`generation.go:55-57` 同偏移覆盖会丢失中间 resize 的重排效果。须定义尺寸序号与存档续接，或统一合并后才应用。
- **静默期与溢出。** `pump.go:131,210-245` 代次机制仅有数据时宣告，且先发恢复字节。明确无输出时也立即宣告尺寸，重置后尺寸先于恢复字节。
- 建议将保证收敛为「所有端按宿主确定的同一输出边界解析」。若坚持产生时尺寸，需要生产端提供有序边界，标准 SSH 无法保证。

**2. A 卡不能原样派发。**
- `TERM-size-A.md:24` 目录写错。SSH 实现在 `mesh/connsvc/`，须纳入 `stream_pty_reconnect.go`、`stream_pty_ssh_open.go`、`stream_pty_hosted.go:85-88` 及相关测试。
- `proto/control_protocol.go:103`、`connsvc/peer_control.go:192-196` 须补能力声明与校验，`conn/wire_pty.go:18,26` 补契约别名。现有 `stream_pty_ssh_test.go:409-411` 固定帧序也须迁移。
- `A:18,33-34` 权限要求冲突。`attach_input.go:73,125` 的 shared observer 就是可写方，应明确仅只读 observer 禁止 resize。
- `A:26-35` 补背压跨尺寸、SSH 断线与失败重试、换代、Windows 截断、同偏移多次 resize、静默冷恢复测试，并将 `./connsvc/...` 纳入 race 门禁。

仅静态只读复审，未改文件、未运行 git 或测试。