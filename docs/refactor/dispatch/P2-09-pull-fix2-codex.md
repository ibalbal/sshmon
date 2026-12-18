# P2-09 契约 v2 · 收尾修复（fix2，Codex，用户 2026-12-17 批准）

只修 4 项**用户可见**问题（复审原文 `dispatch/P2-09-pull-fix1-review-codex.last.md`）。其余已降级进 BACKLOG，**不要碰**。规则同前：只读相关片段、先 RED 后 GREEN（确定性屏障 / 注入）、定向测试、不运行 git、不跑 test-all、报告 1 页。

1. **恢复等待 provider（P1-A）**：契约 §8——恢复需要取材而当前无合格 provider 时，不结束 PTY / 转发 / 监控，进入可恢复的等待状态（向客户端报 `authRequired(credentialsRequired)` 状态事件，不循环拨号）；同实例 provider 重新登记且原修订仍有效时，**只恢复一次**。Swift：App 重启后对托管 PTY 的 resume 也登记活动（新活动 ID 绑定该附着），使恢复能取材。测试：PTY 附着中 SSE 断开 → 传输失效 → SSE 回来 → 恢复取材一次、PTY 继续；App 被杀重启后 resume → 恢复取材一次。
2. **作废不被远端卡住（新 P0）**：作废顺序改为「锁内封闭 → 取消作用域 context → 等在途 pin 退出 → 关闭」；pin 内所有远端请求 / 应答（含 `tcpip-forward` Listen）必须受作用域 context 约束。测试：远端不回应 `tcpip-forward` 时登出在有界时间内完成并关闭全部旧传输。
3. **转发失败不误杀旧流（P1-E）**：「排空路由」与「强制关闭」分开管理——切换失败只停止新入站，已建立流继续直到自然结束；Swift 本地规划失败（如跳板链超 16 跳）也要通知 netd 停止该规则的新入站并显示错误。测试：同引擎切换新目标认证失败 → 旧流仍收发；本地规划失败 → 旧监听拒绝新入站。
4. **未知实例不默认 App 域（P1-G）**：请求携带的实例 ID 未经 hello 绑定 → `invalidRequest`，删除隐式回退。

## 追加（用户要求其余 4 项一并修，第二阶段）
5+6. **每记录单调发布序号**（退役乱序 + 迟到 C1 重签发，同一机制）：App 对每条记录的每次配置发布分配单调递增 `publishSeq`（持久化，跨重启不回退）；快照、`retire` 请求都携带；Swift 绑定层与 netd 退役都拒绝 / 忽略小于已见最大值的序号。删除仅靠写前校验快照的做法。测试：C2 退役请求迟于 C3 到达 → 被忽略、C3 连接不受影响；迟到的 C1 target → 不能重新签发快照。WIRE / golden 同步。
7. **peer 路径终止墓碑**：`netd/pty_inbound.go`、`connsvc_hooks.go` 复用本机 `ptyhost` 的代次墓碑，同代终止返回 `sessionTerminated`。测试：peer 同代终止后重附着 → 不新建 shell。
8. **OpenSSH 密码可证明**（契约末尾 fix2 裁定）：`authMethod=password` 时 master 加 `LogLevel=VERBOSE`，在认证 stderr 脱敏通道中解析 `Authenticated to … using "<method>"`；方法 ≠ `password` 或缺证明行 → 失败不提交。测试：服务端 `NoClientAuth: true`（none 即接受）→ 失败；正常密码 → 成功且可证明。

验收：`go vet ./...`、`go test -race ./...` 一次、`scripts/e2e/selftest.sh`、SSHMonKit 相关过滤、macOS 相关测试类。完成后写 worktree `docs/refactor/phase-2-evidence/p2-09-pull-fix2.md` 并停止。
