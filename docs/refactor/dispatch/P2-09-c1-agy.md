P2-09 收尾 1（安全修复清单，非新返工轮：按 Codex 逐处定位的精确清单收口）。在 worktree `/Users/y/data/ios/sshmon-wt/p2-09` 当前改动上继续，不要从头开始。

**唯一依据**：`/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-09-r1review-codex.last.md` 第一节 R1–R11 每条「未闭合」的文件:行与场景、第二节全部 P0 / P1、第四节合入阻断清单。逐条修复，不扩大范围。**B.10 `credentialRequired` 不在本步**（下一步单独派发）；本步该场景保持 fail-closed `authRequired`。

重点（Claude 裁定）：
1. **认证尝试整体终止**：取消、超时、拒签、强制验签失败 → 终止整个认证尝试；不得经 x/crypto 继续尝试其他方法（含 keyboard-interactive 无问题直接成功、agent 分支吞掉口令取消）；在接受握手结果、入池、启动 shell 前复核。零新增 shell。
2. **连接池等待者按各自身份**：携带明确材料的等待者只能取得与自己摘要一致的连接；只有「随原会话恢复」的等待者可采用 `resolvedFP`。补「A 摘要拨号中途改用 B 认证、并发明确携带 A」测试。
3. **每主机只认证一次**：monitor 已认证后，自动转发、SFTP、快速连接后续请求必须精确复用原认证身份（同一可信摘要），不得因 `credentials:nil` 在查池前失败，也不得重算无材料摘要导致二次认证。
4. **材料寿命**：转发规则处理不得另存 `creds.Secrets()`；OpenSSH 托管 PTY 走统一 stderr 消费器，迟到认证 stderr 也须脱敏；临时身份文件删除失败有界重试并报告；stderr 缓冲有上限。
5. **不得无限等待**：agent 连接读写截止时间；取消不依赖握手 worker 先返回即可撤销认证状态、关闭 agent 并释放材料；OpenSSH 进程读截止时间竞争修复。
6. **错误分类**：路径变目录、空文件、损坏 / 过期证书等归入停止重试的 `authRequired` 类别；旧格式加密 PEM 解密后核验公钥与声明一致；agent 分支不吞 `ErrInvalidRequest`。
7. **iOS / Swift**：凭据确认按「认证尝试 + 目标版本」绑定，旧确认不得覆盖新记录；配置落盘失败要传播；收到 HTTP 头后取消时主动回收已签发 ticket。
8. **R11 验收**：补完整结构白名单、真正的待应答快照扫描、活连接持有者扫描；保存修复前失败的原始执行日志。

验收：卡中全部命令 + `./scripts/test-all.sh`（direct）PASS。结果追加 `docs/refactor/cards/P2-09.result.md`「收尾 1」，逐条「修复前失败原始日志 → 修复 → 测试名」，证据 `phase-2-evidence/p2-09-c1-*`。冻结契约不足以实现的写「质询」并停在该项。约束：只用 Gemini 4 Neon (XHigh)，不要 monitor，最多 2 个子 agent（Go、Swift），不 commit、不 push，遇弹窗或锁屏只记录不等待。
