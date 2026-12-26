## 验收结论

**L1 通过，L2 本机实测通过，`neo` 远端验收受权限和认证阻塞。**

已实际执行一次 `kill -9 SSHMonApp` 并重新启动 HandsOnSignedE。`sshmon-netd` 全程存活，未被重启。

全部 7 份脱敏日志已保存至 [live-neo 证据目录](docs/refactor/phase-2-evidence/p2-08/live-neo/)。

### 1. 验收总表

| 测试项 | 结果 | 证据 |
|---|---|---|
| L1 签名、进程、LaunchAgent | ✅ PASS | [健康检查](docs/refactor/phase-2-evidence/p2-08/live-neo/l1-signed-e-health.log) |
| `neo` 识别及路由规划 | ✅ PASS | [发现记录](docs/refactor/phase-2-evidence/p2-08/live-neo/neo-discovery.log) · [规划](docs/refactor/phase-2-evidence/p2-08/live-neo/neo-plan.log) |
| L5 `conn-lan.sh` | ❌ FAIL | [LAN 日志](docs/refactor/phase-2-evidence/p2-08/live-neo/l5-conn-lan.log) |
| L4 `conn-direct.sh` | ❌ FAIL | [SSH 日志](docs/refactor/phase-2-evidence/p2-08/live-neo/l4-conn-direct.log) |
| `neo` 多端 Attach、尺寸与抢控 | 🔒 BLOCKED | [第 1–28 行](docs/refactor/phase-2-evidence/p2-08/live-neo/live-multi-attach-term-size.log#L1) |
| 本机多端 Attach、尺寸与抢控补测 | ✅ PASS | [第 173–311 行](docs/refactor/phase-2-evidence/p2-08/live-neo/live-multi-attach-term-size.log#L173) |
| L2 App 强杀、重启、netd 保活 | ✅ PASS | [第 67–100 行](docs/refactor/phase-2-evidence/p2-08/live-neo/l2-kill9-app-reattach.log#L67) |
| L2 本机 PTY 续传与控制权恢复补测 | ✅ PASS | [第 101–148 行](docs/refactor/phase-2-evidence/p2-08/live-neo/l2-kill9-app-reattach.log#L101) |
| L2 `neo` 远端 PTY 续传 | 🔒 BLOCKED | [第 7–14 行](docs/refactor/phase-2-evidence/p2-08/live-neo/l2-kill9-app-reattach.log#L7) |

L6、L7 未运行，本轮实际路由为 LAN。

### 2. `neo` 精确信息

| 属性 | 实测值 |
|---|---|
| 节点 | `ly's MacBook Neo` |
| Node ID | `fe8aaf57-b643-5324-a144-8438921aadf7` |
| 系统 | macOS / darwin，0.7.9 |
| 状态 | 在线 |
| Mesh 路由 | `lan` / `netd` |
| RTT | 初始 6 ms，结束时 36 ms |
| 接口 | `en0`，`bypassTUN=true` |
| LAN endpoint | `192.168.10.144:58557` |
| SSH | `y@192.168.10.144:22` |
| SSH 规划 | `direct` / `sshcore` |
| Mesh PTY | `allowHostPTY=false` |
| 宿主 SSH | `allowHostSSH=true` |

本机不存在 `~/.ssh/config`。通过 Mesh 节点信息及主机名解析确认了 SSH 目标。

| PTY 基线 | 测试前 | 清理后 |
|---|---:|---:|
| 本机 | 0 | 0 |
| `neo` | HTTP 403 | HTTP 403 |

远端会话数量因策略拒绝而无法核实，没有对任何远端已有会话执行关闭操作。

### 3. L2 真实强杀结果

| 指标 | 实测结果 |
|---|---|
| SSHMonApp PID | `66896 → 40151` |
| sshmon-netd PID | `66934 → 66934` |
| 强杀至重新拉起 | 3.713 秒 |
| 离线期间 `/v1/status` | 三次均 HTTP 200 |
| `resumeOffset` | 1180 |
| 离线 `currentOffset` | `1192 → 1216 → 1240` |
| 重连前 `currentOffset` | 1288 |
| 回放区间 | `1180 → 1300` |
| `resumed` | `true` |
| 控制权恢复 | `controller` |
| Tick 连续性 | 20/20，零缺失、零重复、顺序正确 |
| 恢复后命令 | `L2_AFTER_RECOVERY_OK` |
| 临时会话清理 | PASS |

[完整 L2 日志](docs/refactor/phase-2-evidence/p2-08/live-neo/l2-kill9-app-reattach.log)

由于 `neo` 无法建立 PTY，我使用同一 live netd 的本机临时 PTY 补测。重连由独立 Python 客户端使用原实例和租约完成，App 自身的 UI 自动续接尚未验证。

### 4. 多端控制权补测

全部本机断言通过。

- Client 1 初始为 controller，尺寸 `100×30`。
- Client 2 以 observer 接入，收到宿主权威尺寸 `100×30`。
- Observer Resize 未改变宿主尺寸，`stty size` 返回 `30 100`。
- Observer 写入收到 `control_denied`，禁止执行的标记未出现。
- `claim_control` 后双方角色正确交换。
- 双端收到 `60×20`，`stty size` 返回 `20 60`。

[关键帧与断言，第 267–292 行](docs/refactor/phase-2-evidence/p2-08/live-neo/live-multi-attach-term-size.log#L267)

### 5. 发现的异常

| 异常 | 实际原因及证据 |
|---|---|
| Mesh PTY 无法建立 | `policyDenied / notPermitted`，[第 5 行](docs/refactor/phase-2-evidence/p2-08/live-neo/live-multi-attach-term-size.log#L5) |
| SSH 主机名连接失败 | `hostKeyUnknown`，[第 9 行](docs/refactor/phase-2-evidence/p2-08/live-neo/l4-conn-direct.log#L9) |
| SSH IP 连接失败 | `authRequired / credentialsRequired`，[第 28 行](docs/refactor/phase-2-evidence/p2-08/live-neo/l4-conn-direct.log#L28) |
| E2E 脚本错误诊断不足 | 两个脚本均只报告首帧不符合预期，实际错误需要独立解析 wire 帧 |
| 初始角色字段差异 | 实际为 `session.control.role`，`presence_update` 使用 `yourRole`，[第 52 行](docs/refactor/phase-2-evidence/p2-08/live-neo/live-multi-attach-term-size.log#L52) |

本轮未发现已确认的本机 PTY 仲裁或续传功能缺陷。早期测试客户端的字段解析错误和 shell 初始化超时均已保留记录，修正测试方法后复测通过。

### 6. 安全与交付自检

- ✅ `sshmon-netd` PID 和启动时间均未改变。
- ✅ HandsOnSignedE 已重新启动并稳定运行。
- ✅ 本机临时 PTY 全部清理，`/tmp/` 测试脚本已删除。
- ✅ 七份日志敏感信息扫描零命中。
- ✅ Git 前后对比仅新增指定证据目录，原有未跟踪文件保持不变。
- ✅ 未修改源码、文档、SSH 信任、系统网络或全局调试环境。
- ✅ 未执行 `xcodebuild test`、commit 或 push。

### 7. 剩余验收项

| 项目 | 解锁条件 |
|---|---|
| `neo` 远端 L5、多端及 L2 | 开启 `neo` 宿主 PTY 权限 |
| L4 SSH | 已信任的主机身份及可用的非交互认证 |
| L9 netd 重启恢复 | 另行授权重启 `sshmon-netd` |
| ④b 强制中继 | 另行授权 `AIRTTY_DEBUG_RELAY_ONLY=1` 调试环境 |

**当前不能将 `neo` 远端验收标记为通过。** 最直接的下一步是开启 `neo` 的宿主 PTY 权限，再复跑远端场景。