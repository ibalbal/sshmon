P2-02b-1b-i 返工 1（唯一一轮）。依据：Codex 交付审查 `/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-02b1b-i-review-codex.last.md`，裁定 REJECT。Claude 裁定：**B1–B11 全部修复**（均为正确性 / 契约硬性要求 / 证据真实性），并同时处理第 2 节中两处结构问题：
- 首次 `.attached` 不得无条件重置 `parsedOffset` / `parsedShellGeneration`：集中一处区分「首次新建、从存档恢复后的首次附着、同 PTY 续接、新 PTY 替换」四种身份与偏移基线（第 ii 段将从「恢复」入口注入存档偏移，本段只留内部参数，不暴露公开存档 API）。
- 内部关闭操作返回本次请求的不可变裁定（B3 同修），公开 `close()` 签名不变。
另两条（片间调度、统一输入与应答准入）随 B1 / B5 一并按审查意见落实。

每条修复：先写能在修复前失败的确定性回归测试，再改代码；结果中逐条列出「修复前失败证据 → 修复 → 测试名」。B11 的基准改用固定真实日志语料（可复用 P2-03 的 `p1-06-test-all.log`，固定 SHA-256），并在结果中更正此前「真实日志」的表述。冻结的 Connection 或 SwiftTerm 只读接口若不足以实现（B1 的原子保证、B10 的锚点），写进结果「质询」并停在该项，不得自行修改。

范围不扩大：不做存档实现、按键编码、旁观权限功能。验收：两包测试 + TSan、真实语料 Release 基准、`check-unwired-hooks.sh`、`./scripts/test-all.sh`（direct）PASS。结果追加到 worktree `docs/refactor/cards/P2-02.result.md` 新节「2b-1b-i 返工 1」，证据 `p2-02b1b-i-r1-*`。

约束：只用 Gemini 4 Neon (XHigh)；不要 monitor，最多 3 个子 agent（按文件归属拆分）；不 commit、不 push；遇弹窗或锁屏只记录不等待。
