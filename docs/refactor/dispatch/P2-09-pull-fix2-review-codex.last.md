# P2-09 契约 v2 · fix2 核对

**结论：REJECT。8 项中 7 项已闭合，P0-4 仍有跳板认证缺口。未发现本轮新增的 P0/P1。**

指定 direct、MAS 两份 `summary.txt:10` 均为无标记 PASS。本次仅做静态核对，未修改文件、运行 Git 或重跑测试。

## 一、逐项核销

| 编号 | 判定 | 代码依据与触发场景 |
|---|---|---|
| P0-4 | **未闭合** | `openssh/argv.go:173,224–226,333–359`。最终目标已验证密码证明，但显式密码跳板仍可通过 `none` 认证，详见下文。 |
| P1-A | 已闭合 | `business.go:265–298`、`stream_pty_ssh_open.go:159–168`、`ConnectionClient.swift:99–127`。SSE 中断后保留恢复需求，等待同实例重新登记；冷启动 resume 可登记新活动。 |
| P1-D | 已闭合 | `AirTTYCredentialBinding+Snapshots.swift:32–48`、`AirTTYCredentialBinding.swift:117–129`。同路径换证后，迟到的 C1 目标或跳板不能覆盖 C2 声明。 |
| P1-E | 已闭合 | `portforward.go:30–43,240–241,396–408`、`AirTTYPortForwardStore.swift:73–90`、`maintenance_forwards.go:176–180,215–228`。切换认证失败保留旧流；本地规划失败停止新入站并显示错误。 |
| P1-F | 已闭合 | `pty_inbound.go:215–217`、`connsvc_hooks.go:220–221`、`AirTTYTerminalAttachment.swift:443–447`。peer 同代终止返回 `sessionTerminated`，不会触发自动新建。 |
| P1-G | 已闭合 | `control_protocol.go:79–93,111–116`、`business.go:170–173`。未经 hello 绑定的非空实例 ID 返回 `invalidRequest`。 |
| 新 P0 · pin 阻塞 | 已闭合 | `pool_scope.go:287–308`、`pool_lease.go:164–190,215–217`。远端不应答 `tcpip-forward` 时，取消作用域可解除 pin 等待并关闭旧传输。 |
| 新 P1 · 退役乱序 | 已闭合 | `AirTTYPublicationSequence.swift:15–25`、`ConnectionClient+Retire.swift:44–54`、`pool_retire.go:36–45,73–79`。C3 先到、C2 后到时，池锁内拒绝旧序号，保留 C3 连接。 |

## 二、唯一必修项

**P0-4 · OpenSSH 显式密码证明未覆盖跳板。**

契约 §6 第 49 行及 fix2 裁定第 87 行要求显式密码认证必须证明实际接受了密码。

- `openssh/argv.go:173,224–226` 仅根据最终目标的 `AuthMethod` 启用证明。
- `openssh/argv.go:333–359,371` 保留跳板自身的认证方法，但独立启动的跳板 SSH 进程没有对应的证明检查。
- `openssh/identity.go:19–21` 的方法限制仍不能排除 `none`。

**触发场景**：强制 OpenSSH，跳板设置 `password` 且服务端允许 `NoClientAuth`，最终目标使用正常私钥认证。跳板无需接受密码即可建立转发，最终 master 仍可成功提交。该路径无需竞态。

必须对每个显式密码跳板独立验证认证方法，缺失证明或方法不符时拒绝提交。补真实跳板 `none` 失败及正常密码成功用例。现有 `openssh_password_proof_test.go:17–34` 仅覆盖最终目标。

## 三、分级结论

本轮未发现其他新增 P0/P1。上述缺口属于原 P0-4 的遗漏路径，按契约安全要求阻断验收。

**R1 + R2 暂不批准，仅需补齐 P0-4。**