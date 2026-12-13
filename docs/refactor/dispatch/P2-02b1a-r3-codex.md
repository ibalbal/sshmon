你是 Codex（AirTTY 重构的执行代理；agy 额度用完，用户 2026-12-13 改派），执行 **P2-02b-1a 收口修复（返工 3，最后一轮）**。顺序完成，不 commit、不 push。

**工作目录**：worktree `/Users/y/data/ios/sshmon-wt/p2-02b1a`（分支 `refactor/p2-02b1a`，基线 3d456fd），其中未提交改动是 agy 前三轮的成果，保留全部改动，只在其上修这 11 项；不进入主工作区 `/Users/y/data/ios/sshmon`（只读其中的 dispatch 与契约文件）。开始前先 `git status` 盘点。

## 依据
复审 `/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-02b1a-r2review-codex.last.md` 第一、二节（每项有 `文件:行` 与反例时序）。契约 `docs/refactor/cards/P2-00-interface.md` §2「2b-1a 阻断修复补定」不变。

## 只修下面 11 项（每项给出修法，按此实现；不做任何其他改动）

| # | 问题 | 修法 | 必测（确定性屏障复现复审中的反例时序） |
| --- | --- | --- | --- |
| N1 | 关闭裁定清理 `Session.mu → Host.mu`，与列表 / 撤权 / CloseAll 的 `Host.mu → Session.mu` 反向，可死锁 | Session 不再获取 `Host.mu`：裁定 TTL 等配置在创建 Session 时作为不可变值传入（或原子值），`pruneCloseStatesLocked` 只用会话内数据 | 持有一条关闭裁定时并发 `CloseAll` / 撤权 / 列表 + 关闭请求，限时完成；`go test -race` |
| P0-4 | 凭租约恢复 controller 并降级另一逻辑附着时沿用同一租约 | **每段控制权签发新租约**：凭有效租约恢复、claim、移交都签发新 lease，旧 lease 立即失效 | 旧 bridge A 持 L → B 用 L 续接得新 L′ → A 未收降权即断链 → A 以 controller + L 续接 → 只能是 observer |
| P0-3 | 跨 handle 接管时旧 pending 用新 handle 当前权限序号标记，期间升权可绕过 | 旧 pending 只有在新 handle **自创建起一直可写**（从未观察到 observer / 未知 / 失权）时才可补发，否则整体丢弃并恰好一次 `.discarded` | 在新 handle 处理升权与 `adopt` 之间建立屏障：observer→controller、controller→observer→controller 两种顺序 |
| P0-5 | SSHCore 关闭时缺退出状态的 `Wait()` 错误被转换为 `PTYFrameExit` | 只有拿到真实退出状态才发 Exit；关闭中 `Wait()` 返回非退出状态错误时按 `exitError` 结束（客户端得到带错误的 `.ended`） | 夹具不发 `exit-status` 时关闭 → 带错误结束；发 `exit-status` 时 → Exit 带退出码；修正 `TestSSHCoreHostedReplayRefreshAndClose` 的预期 |
| P0-6① | 拒绝帧写出后才置 `sent`，期间新请求 B 被当作 A 的重复而吞掉 | 宿主收到**不同 requestID** 的关闭请求即视为客户端已处理完上一个请求：把 A 标为已确认，按 B 正常裁定；同 requestID 才视为重复 | 写出 A 的拒绝与置 `sent` 之间插屏障，客户端立即发 B → B 得到自己的裁定 |
| P0-6② | 64 个逻辑身份上限时可淘汰仍有未确认裁定的记录 | 淘汰只选无未确认裁定的记录；全部都有未确认裁定时，新关闭请求得到明确的协议错误（有界，不淘汰） | 65 个逻辑身份、全部持未确认裁定且 leg 断开 → 无一被淘汰，第 65 个得到明确错误 |
| P1-1 | `.error` 终态绕过派生事件成本校验 | 终态事件与普通事件走同一计费校验；超限时以非重试协议错误替代原错误交付 | 140,000 个 `/` 的错误 message（编码后 > 256 KiB）→ 协议错误终态 |
| P1-2 | opening 期间已安装的新 handle 已接纳 L1，升级终态时被跳过；半帧 `commitFrame` 可使排空永久等待 | 终结路径以「当前已安装 handle」为准排空其已接纳 L1 与输入反馈（含 opening 阶段）；停止读取时取消读任务的未完成帧，不等待它自然结束 | 复审 P1-2 的 6 步时序；另测 opening 收到已创建 handle 时触发升级 |
| N2 | 交接补发中途终止，局部变量里的暂存块没有最终处置 | 暂存块保存在 activity 状态里直到逐块发送或处置；`beginStop` 先对剩余块恰好一次 `.discarded`，再结束反馈流 | 多块补发、第一块阻塞时 exit / 上游错误 / 升级 → 未发送部分恰好一次丢弃反馈 |
| N3 | draining 中再次 `close()` 等待排空任务，消费者内调用时互等 | draining 中 `close()` 立即返回，不等待排空任务；结果仍经事件流交付 | 消费者处理事件时、L2 满且已进入 draining，调用 `close()` 限时返回 |
| 测试 | 跨 handle 权限测试未固定先后 | `AirTTYPTYHandoffBarrierTests.swift:291–357` 改为显式屏障（与 P0-3 同） | — |

## 验收
- `cd mesh && go vet ./... && go test -count=1 ./... && go test -race -count=1 ./connsvc/... ./conn/... ./ptyhost/... ./frame/...`
- `swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-02b1a-spm`；原卡 TSan 命令
- `./scripts/check-unwired-hooks.sh`；`./scripts/test-all.sh` 结论 **PASS**，再跑 `--track mas`（只允许已知基线失败）

## 交付
`docs/refactor/cards/P2-02.result.md` 新增「2b-1a 返工 3（收口）」节：11 项逐条（改了哪个函数、测试名、结果）。证据 `docs/refactor/phase-2-evidence/p2-02b1a-r3-*`。

## 续跑说明
如果中途停止后被续跑：先 `git status` 与读结果文件盘点，只完成未完成的项，不重做。
