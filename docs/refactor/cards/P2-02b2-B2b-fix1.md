# P2-02b-2 B2b · 返工 1（agy，单进程；本卡唯一返工轮）

**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 依据：`docs/refactor/dispatch/P2-02b2-B2b-review-codex.last.md`（Claude 已核对并采纳；Claude 原拟的「按 connectionEpoch 无条件同步」被 Codex 以三个反例否决，以下为最终裁定）。工作区 `/Users/y/data/ios/sshmon-wt/p2-02b2`，在现有未提交改动上修改。白名单同 `P2-02b2-B2b.md`。不读 `.git`、不运行 git、不跑 test-all.sh。

## 1. 配置终止：一个所有者、一次结算
- 现状：调度器关闭有 6 个入口（`ParserDriver.swift:141/146/320/361`、`EventHandler.swift:419`、`Restoration.swift:319`）；`ParserDriver.swift:139` 的 `[weak self, gate]` 在 gate 的观察者数组里强引用 gate 自身，形成引用环（泄漏 scope 与引擎）。
- 裁定：**准入门（`TerminalSessionInputGate`）是生命周期所有者**。首次进入终态（detaching / ended / 撤权）时，在同一次转换中取出调度器待决请求，锁外结算 `.closed`。恢复原有单一 writer 回调（删除 `admissionObservers` 数组），删除其余关闭入口。撤权必须显式进入终态（含尚未 `start()`、正等待恢复发布的请求）。
- 边界：`historyOnly` 关闭写入但**仍允许本地配置**，不得把 `isInputClosed` 当作配置终止；已被 `takeNext()` 取走的请求只由当前提交结算一次，不得重复恢复 continuation。

## 2. 远端尺寸：本地布局意图，绑定目标 PTY
- 删除 `pendingRemoteResizeTarget` 及其全部清空 / 补发点（`Configuration.swift:195/204/249/252`、`EventHandler.swift:105/162/188/242/418`、`ParserDriver.swift:326`、`Restoration.swift:330`）。
- 一个所有者维护单槽「本地布局变更意图」`{ size, 目标 PTY 身份 }`：只有本地 `resize` / 配置网格变化产生意图；首次附着时允许绑定；同一 PTY 重连可重新准入发送；换 PTY（`attachEpoch` 变化）时意图按键自动失效、不发送旧目标。
- 回放 / 历史 / 冷恢复引起的网格变化**不产生**发送意图（DECCOLM 132 回放结束后不得把 132 发回 PTY）；首次附着且无本地布局变化时**不发送** resize（保持现有零 resize 断言）。发送前仍由 B1 `validate` 复核。
- 测试：离线期间配置 → 换 PTY → 附着，旧目标不发送；同 PTY 重连补发一次；回放 DECCOLM 不回送；首次附着零 resize。

## 3. 配置帧一致（图片）
- 现状：`TerminalGuardResize.swift:149–155,195–215` 在图片分片重排前已写入新度量 / 网格并发布颜色，随后释放锁；并发 `copyFrame` 可能读到新度量 + 旧图片布局。
- 裁定：一次配置提交对渲染读者是**一个一致帧**——度量、网格、颜色与图片布局同时可见（例如在分片重排完成前不发布新帧，或整份布局在锁外暂存后一次提交，按 SwiftTerm 现有发布机制选择，报告说明）。提交顺序按规格：度量 → 网格 → 颜色 → 光标 → scrollback。
- 测试：多图片、多分片重排期间并发 `copyFrame` 的确定性断言（不得用 sleep / yield）。

## 4. 冷恢复证据
- 补「发布成功后的首个对外帧」为存档尺寸 / 视口 / 历史，再看到最新配置（不得只读 `beforePublish` 钩子）。
- 补「发布受阻期间撤权、取消」两条：待决配置被结算 `.closed`，无泄漏、无重复结算。

## 5. 小项
- `applyConfiguration` 与 `finalizeSearchOutcome` 的「从 guard 同步 scroll 镜像」收为一个 Core 方法，两处调用。

## 交付
RED → GREEN；SSHMonKit 与 SwiftTerm 定向全绿 + 同过滤器 TSan；B1 / B2a 定向不回归；删除符号 grep 零命中。报告追加到 `docs/refactor/phase-2-evidence/p2-02b2-B2b.md` 的「fix1」节（含 §4 自查）后停止。
