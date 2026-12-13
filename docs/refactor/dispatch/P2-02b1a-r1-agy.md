你是 agy（AirTTY 重构的执行代理），执行 **P2-02b-1a 返工 1（唯一一轮返工）**。用 swarm 并行，按下文归属分工，文件不交叉。

**工作目录**：独立 worktree `/Users/y/data/ios/sshmon-wt/p2-02b1a`（分支 `refactor/p2-02b1a`），保留第一轮全部改动，不 commit、不 push，不进入主工作区。

## 先读
1. 审查：`/Users/y/data/ios/sshmon/docs/refactor/dispatch/P2-02b1a-codereview-codex.last.md`（逐条证据与修改建议，本轮以它为准）。
2. 契约 `docs/refactor/cards/P2-00-interface.md` §2 的「2b-1a 返工补定」（Claude 新增，本 worktree 里没有，读主工作区 `/Users/y/data/ios/sshmon/docs/refactor/cards/P2-00-interface.md`）；原卡 `docs/refactor/dispatch/P2-02b1a-agy.md`。
3. 把主工作区契约文件复制进本 worktree 覆盖同名文件（只这一个文件），以便结果与契约一致。

## 必修（全部完成才算通过）
| 编号 | 问题 | 要求 |
| --- | --- | --- |
| B1 | 对端流内重新附着跨代输入 | 按「返工补定 · 流内重新附着的输入代次」：重新附着携带逻辑附着已确认代次，宿主新附着继承它；bridge 缓存输入带代次，不同即丢弃并发 `inputDropped`；Swift 在 `replayBoundary` 可写代次变化时交付 `.shellReplaced`、完成 Q40、发 ACK。测试：真实 G1 → G2 迁移，验证旧输入、关闭请求与 ACK 的归属 |
| B2 | `canWrite` 未覆盖全部写路径 | 「写权限统一在一处校验」；exclusive 旁观者普通写、立即写、断线入队都被拒（不假成功），shared 旁观者可写，重新获得写权限后不补发此前被拒输入 |
| B3 | 输入交接 actor 重入 | 「输入交接只有一种实现」（同时解决 M5）；测试：交接期间 L2 满、并发写入、新流立即 exit / error / EOF，断言 FIFO 与旧输入恰好一次处置 |
| B4 | 多生产者预算被突破 | 「背压预算是硬上限」；恢复严格 `peakBufferedBytes ≤ maxBytes`（L1 1 MiB、L2 256 KiB），在途单独统计；测试：PTY 输出、SSE、输入反馈争抢最后一个槽位；用屏障证明 L2 满后不再从 L1 取、L1 满后不再启动下一次读帧（同时解决 M1 的估算计费与无界旁路） |
| B5 | 认证去重测试掩盖重弹 | 「认证提示去重以呈现为准」；记录真实 `nil → prompt` 次数；补合法新挑战、旧 epoch 真实迟到、真正排队的输入、取消、不可重试失败；ticket 屏障放在响应头写出之前。允许修改 `AirTTYPromptPresenter.swift` |
| B6 | 旁观者迁移与关闭 | 「重新附着不改变角色」「关闭由宿主裁定」；测试：controller 已离开、旧 leg 已移除后旁观者重新附着仍是旁观者；角色变化与 close 交错；宿主拒绝在控制洪峰下仍恰好一次 |
| B7 | `upgradeRequired` 未覆盖全部阶段 | 「终止性协议状态」；真实 socket 测已附着、等待恢复、手动重连三种升级 |
| B8 | 门禁与交付证据 | 见「验收」 |
| M2 | Swift 未来代次边界无上限 | 限制待生效边界数量与跨度，异常序列为协议错误；用游标消费，不 `removeFirst` |
| M3 | ACK 生产解码与 golden 不一致 | 宿主按 `type` 分派后走专用严格 ACK 解码器；测缺字段、非法值、未知字段、过期 ACK |
| M4 | 写 / resize 失败测试假绿 | 删掉测试里手动 `interruptTransport`；用真实 socket 半关闭建立唯一读端结局；`AirTTYTerminalAttachment` 的写入与 resize 不用 `try?` |
| M6 | 跨 handle 单调性 | 同一托管会话续接时，续接偏移与可写代次不得倒退（历史输出代次低于可写代次合法）；新会话重建基准 |
| M7 | 关键竞态测试 | 两个确定性屏障：换代通知因输出背压未到达时旧输入到达；`inputData` 释放锁后、`WriteGeneration` 前完成换代 |
| M8 | 测试等待与清理 | 所有关键等待有 deadline 且失败时释放屏障、关闭 socket、等待任务退出；删除 `ConnectionClientSocketTests.swift:203` 的 25 ms sleep |

可选（做了列出）：O1 `callerAccessScopeLocked` 移到独立文件；O2 统一 64 KiB 常量；O3 代次边界裁剪改头部索引。

## 文件归属（swarm）
| Agent | 范围 |
| --- | --- |
| G · Go | B1（宿主与 bridge）、B6 宿主侧（角色保留、拒绝必交付通道）、M3、M7 Go 部分；`mesh/connsvc/**`、`mesh/ptyhost/**`、`mesh/proto/**`、`mesh/conn/**` 及测试 |
| S-in · Swift 输入 | B1 Swift 部分、B2、B3、M5、M6；`AirTTYPTYActivity.swift`、`AirTTYClientPTY.swift`、`ConnectionClient.swift`、`AirTTYPTYFrameSplitter.swift`（M2）及对应测试 |
| S-flow · Swift 交付 | B4、M1、B6 客户端关闭、B7、M4；`AirTTYStreamBuffer.swift`、`AirTTYStreamFrame.swift`、`AirTTYTerminalAttachment*.swift`、`ConnectionEventStore.swift` 及对应测试 |
| S-auth · 认证 | B5；`AirTTYPromptPresenter.swift`、`AirTTYTerminalAttachmentAuthDedupTests.swift`、`ConnectionSocketScript.swift` / `ConnectionScriptPrimitives.swift`（屏障）|
| verifier | M8 全面检查、门禁与结果 |

## 验收
- `cd mesh && go vet ./... && go test -count=1 ./... && go test -race -count=1 ./connsvc/... ./conn/... ./ptyhost/... ./frame/...`（`./frame/...` 单独给出证据）
- `swift test --disable-sandbox --package-path Packages/SSHMonKit --scratch-path .build/p2-02b1a-spm`
- 原卡 TSan 命令（记录命中测试名与数量）
- `./scripts/check-unwired-hooks.sh`
- `./scripts/test-all.sh` 结论 **PASS**，再跑 `--track mas`；结果写 summary 路径、真实进程必跑用例名称与结果
- 原卡验收 1–11 逐项列出对应测试；本轮审查表中「部分覆盖 / 不通过」的 3、5、6、7、8、9、10 补齐
- `git grep -n "try? await.*\(write\|resize\)" Packages/SSHMonKit/Sources/SSHMonCore/Connection` 为 0

## 交付
`docs/refactor/cards/P2-02.result.md` 写「2b-1a」（若首轮未写）与「2b-1a 返工 1」两节：逐条（B1–B8、M1–M8）怎么改的、删了什么、测试名、各层预算实测（严格上限与在途分开）、每个 agent 改的文件；交给 P2-05/06 的体验风险：平台关闭路径先取消事件消费再 close，旁观者的 `controlDenied` 可能无人消费（审查第六节）。证据放 `docs/refactor/phase-2-evidence/p2-02b1a-*`。
