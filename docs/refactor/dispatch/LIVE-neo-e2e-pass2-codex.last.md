## Pass 2 验收结果：全部通过 ✅

真实远端 `ly's MacBook Neo` 已确认在线，`allowHostPTY=true`、`allowHostMetrics=true`。**四组场景全部 PASS，未发现产品功能缺陷。**

| 验收场景 | 结果 | 关键实测数据 | 证据 |
|---|---|---|---|
| L5 LAN Mesh | ✅ PASS | `lan/netd`、`en0`、RTT 6 ms、`bypassTUN=true`、exit 0 | [日志 L3–36](docs/refactor/phase-2-evidence/p2-08/live-neo/l5-conn-lan-pass2.log#L3) |
| L3 跨机多端 | ✅ PASS | Observer 保持 100×30、拒绝写入、抢控后双端同步 60×20 | [日志 L28–136](docs/refactor/phase-2-evidence/p2-08/live-neo/l3-neo-multi-attach-term-size.log#L28) |
| L2 远端强杀重连 | ✅ PASS | App 强杀后远端持续输出，原租约恢复 controller，20/20 连续 | [日志 L62–166](docs/refactor/phase-2-evidence/p2-08/live-neo/l2-neo-remote-kill9-reattach.log#L62) |
| Bonus SFTP + Metrics | ✅ PASS | SFTP v3、REALPATH 成功、两条真实 CPU/内存/负载样本 | [日志 L5–29](docs/refactor/phase-2-evidence/p2-08/live-neo/l5-neo-sftp-metrics.log#L5) |

### L2 核心验收

| 检查项 | 实测结果 |
|---|---|
| SSHMonApp PID | `40151 → 66058` |
| sshmon-netd PID | `66934 → 66934`，全程存活 |
| App 死亡期间远端 currentOffset | `622 → 654 → 686 → 718` |
| 断点恢复 | `resumeOffset=622`，`replayFrom=622`，`replayUntil=766` |
| 控制权恢复 | `resumed=true`，直接恢复 controller，零次 `claim_control` |
| 输出连续性 | 首段 01–03，回放 04–12，实时 13–20，DONE 一次 |
| 恢复后写入 | `NEO_L2_AFTER_RECOVERY_OK lys-MacBook-Neo.local` |

### 基线与安全自检

| 项目 | 验收前 | 验收后 |
|---|---|---|
| 本机 PTY | 0 | 0 |
| neo PTY | 1 | 1 |
| neo 原有会话 | `3CB184AB-963C-4F02-ABF9-C5200E8761FA` | 相同 ID，仍存活 |

- ✅ 四份新日志敏感信息扫描通过，零凭据泄漏。
- ✅ Pass 1 全部七份日志校验值一致。
- ✅ `/tmp/` 临时脚本已删除，源码和受跟踪文档无修改。
- ✅ Codex CLI 指定模型只读对抗复审通过。

**两项执行记录说明：**

- L2 首次因七条 tick 同批到达触发脚本断言，在强杀前安全中止。调整逐帧读取后完整通过。[证据 L42–63](docs/refactor/phase-2-evidence/p2-08/live-neo/l2-neo-remote-kill9-reattach.log#L42)
- LAN 脚本退出后仍保留已退出的临时会话记录，经定向 DELETE 204 清理后恢复基线。[证据 L28–35](docs/refactor/phase-2-evidence/p2-08/live-neo/l5-conn-lan-pass2.log#L28)

工作区另有两个执行期间出现的未跟踪 `ACC-v3-opus-vs-codex*.md` 文件，未触碰。本轮仅新增指定的四份证据日志。

**结论：neo 跨机连接、终端仲裁、断连保活、租约恢复、SFTP 与监控均已完成真实验收。**