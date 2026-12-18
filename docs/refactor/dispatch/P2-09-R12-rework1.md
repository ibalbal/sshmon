# P2-09 R1+R2 返工 1（唯一一轮返工）

工作区：`/Users/y/data/ios/sshmon-wt/p2-09`（在现有未提交改动上继续，不得回退已通过门禁的修复与检查点 0a 的 Go 1.25 升级）。不要读 `.git` 目录内部文件，基线用 git 命令确认。
实现者：用户为 R1+R2 指定 Claude。子代理并行：**R1-W**（Go，只写 `mesh/**`、`scripts/e2e/**`）、**R2-W**（Swift/iOS/macOS，只写 `Packages/SSHMonKit/**`、`App/**`）。主代理独占：`docs/**`、`scripts/test-all.sh`、`scripts/lib/**`、结果文件、总门禁与跨端真实场景；各子代理仅可额外写入自己命名空间下的检查点报告与证据日志 `docs/refactor/phase-2-evidence/p2-09-r12-rw1-<R1W|R2W>-*`，不得修改共享契约、任务卡、结果文件及对方证据。共享契约由主代理先冻结，子代理只读；实现中发现契约无法表达时停下报告主代理，不得自行修改协议。
依据：**P2-11 B.21（K1–K10，本卡唯一接口依据）**，以及 B.11–B.19（与 B.21 冲突处以 B.21 为准）；审查原文 `dispatch/P2-09-R12-review-codex.last.md`（每项的文件:行与触发场景以它为准）；讨论 `dispatch/P2-09-R12-rework1-design-codex{,-r2}.last.md`；结果文件 `cards/P2-09-R12.result.md`。

## 审查问题 → 规格 → 检查点

| 审查项 | 规格 | 负责 | 检查点 |
|---|---|---|---|
| P0-1 授权未绑定传输代次 | K8-1–3 | R1-W | 2 |
| P0-2 撤权未贯穿（含握手内信任替换） | K5、K8-5/6 | R1-W；R2-W 发 revoke 与取消 | 2 |
| P0-3 证书降级、混合挑战 | K1-4、K7-1–3 | R1-W | 1 |
| P0-4 iOS 清单失败后 GC 删光凭据 | 本卡 §检查点 1 | R2-W | **1（最先）** |
| P0-5 退役后迟到发送 / 交付 | K9-1–5 | R2-W | 2 |
| P0-6 旧目标换新权限、HOST_SSH 容忍过宽、编辑器按 UUID 取新版本 | K1-1/2、K9-9 | R2-W；R1-W 校验 | 1–3 |
| P1-1 第二套身份推导 | K1-3/6 | R1-W | 1 |
| P1-2 AuthAttempt 初始化 / signer 元数据竞态 | 本卡 §检查点 1 | R1-W | 1 |
| P1-3 借用传输沿用首个业务的会话参数 | K8-4 | R1-W | 2 |
| P1-4 SFTP 持有材料、101 后授权失败 | K4-3/5、K9-1/2 | R2-W；R1-W SSE | 3 |
| P1-5 来源分组不一致、错误手输密码借旧授权 | K7-5/6、K9-7 | 两端 | 3 |
| P1-6 Handle/Offer 落 peer | K2、K3 | 两端 | 3 |
| P1-7 iOS 编辑读失败成空、迁移部分提交 | 本卡 §检查点 1 | R2-W | 1 |
| P1-8 档案材料变化未撤权 | K9-6 | R2-W | 2 |
| P1-9 缺失专项与错误测试预期 | 本卡 §检查点 4 | R1-W | 4 |
| C.1 补测与确定性 barrier | 本卡 §共同 | 两端 | 2–4 |
| 检查点 0a 发现：e2e 脚本未迁移 | K3、K10 | R1-W | 3 |
| 检查点 0a 发现：MAS 测试编译失败 | K9 | R2-W | 1 |

## 检查点 0（主代理）
- 0a ✅ Go 1.25.14 + x/crypto v0.55.0，统一工具链脚本，agent 空闲缺陷修复（结果文件「检查点 0a」）。
- 0b ✅ B.21 K1–K10 草案 → Codex 接口审查（`P2-09-R12-rework1-interface-codex.last.md`）→ 定向修订已并入 → 冻结。不占返工轮次。

## 检查点 1 · 独立风险关闭
**R2-W（先做 P0-4，单独验收后再做其余）**
- **P0-4**：清单加载状态机——可信已提交清单：发布 / 提交 / GC 均允许；确认首次初始化：允许空状态与首次原子提交，GC 禁止直至首次可信提交；可信旧版配置：受限加载与受控迁移，不清理未确认归属材料；暂不可读、损坏、scope 不符：保留此前可信状态，禁止提交与 GC；版本过期或并发写入：不发布过期版本、拒绝过期提交、不基于旧版本回收。GC 与提交走同一写入协调（覆盖「写新修订 → 发布清单 → 回收」全过程），GC 限当前账号作用域；无账号标识且无法证明归属的遗留材料保留。旧版 `servers.json`/`jumps.json` 读失败不得视为「从未保存」。曾成功加载已提交清单的 Vault 在运行期间发现清单消失时，不得重新进入首次初始化状态；加载失败后的读写保护同样作用于 reload、commit 与 collectGarbage，而不只是启动路径。可信清单不能只靠 JSON 解码成功判定：引用结构不完整、scope 不符、修订缺失均为不可信。零删除测试：损坏清单、可解码但引用不完整、锁定、其他账号材料、运行中清单消失、并发提交期间 GC、首次安装可保存第一台服务器。
- **P1-7（编辑安全部分）**：编辑器区分未修改 / 主动清空 / 读取失败（禁止 `try?` 成空）；迁移事务（主机及依赖跳板一次提交一次发布）先做成可独立测试的事务。迁移进入 leader 准备阶段放检查点 2，未走 SSH 零取材的真实验证放检查点 3。
- **K1-1/2**：`credentialRevision` 由注册表产生与维护（稳定、按变化规则更换）；Swift 编解码与 golden 登记。
- MAS 专属测试 `AirTTYMASRemoteProbe.swift` 迁移到凭据来源接口，`--track mas` 编译通过。

**R1-W**
- **K1 wire 先行**：`credentialRevision` 字段、校验与 `target.credentialRevision.json` 等 K1 golden 在本检查点首先完成并通知 R2-W（两端 golden 一致是本检查点通过条件）。Go 自动解析 ProxyJump 的来源标识与修订（K1-1）。
- **K1-3/4/5/6**：唯一 `AuthDeclaration` 构造器；删除 `targetConstraint` JSON 摘要；证书策略三处检查；「身份不可完整证明」状态；跳板借用条件。
- **K7-1–3**：基于 `AuthCallback` 的唯一认证调度器，一次一个候选，sent / accepted 区分；删除以 `sentFactors()` 为实际身份。
- **P1-2**：`AuthAttempt` 取消处理器在生命周期锁下发布；signer 元数据不可变副本或全程持锁；barrier + `-race` 用例。

**通过条件**：iOS 配置加载失败零删除（上列全部场景）；证书被拒而裸钥 / 密码可成功时零降级报文；MFA 部分成功、被拒密码后密钥成功、零问题挑战、认证终止后无备用候选；被拒密码不进入身份；两端 `credentialRevision` golden 一致；实际代理变化、Go 生成的 ProxyJump、无 inline 材料跳板、加密 PEM 无法验证时的身份判定（P1-1）；`--track mas` 编译通过。

## 检查点 2 · 授权核心
**R1-W**：K8（传输代次、原子提交、Borrow 只取自身代次、Suspended、RecoveryAuthority 与恢复版本、flight 分组）；K5（状态机、revoke 新语义与预撤销摘要、信任修订统一提交点含握手内替换、容量与封闭、锁序）；K8-4 会话参数。
**R2-W**：K9-1–5（无材料 Lease、一次性密码保存事务、业务发起时固定原始绑定、Pending Offer 先登记、实际写入前校验、迟到成功统一处理、修正 `P209R2AuthorizationTests.swift:284–312`）；K9-6（材料写入即更换修订并递归退役、revoke）；K9-8 提示绑定；迁移进入 leader 准备阶段与受控快照替换；建立 K2/K4/K6 的协议替身（Fake 与真实实现同一行为矩阵），供检查点 3 接线。
**R1-W 同时**：K2/K4 的共享字段与错误码类型先落地（不接线），供 R2-W 协议替身使用；K2 Planner 零原始材料改造（FIDO2 判定改用公开密钥 / `.pub` / 已声明元数据）。

**通过条件**（进入检查点 3 的前置）：H2 永远取不到 T1；断开 T1 后 H1 不取得 T2；正常复用仍只认证一次；撤权在签票、消费、认证方法调度、签名、握手提交、租约取得、业务 channel 创建各窗口确定性生效（含撤权先于 Offer 登记、握手内信任替换）；并发恢复只一次提交且不被借用方撤销；连续两次断线恢复；Swift 退役在读材料后、连接 socket 后写入前、业务完成后交付前、提示保存前四个窗口生效（P0-5）；monitor → PTY、tmux A → tmux B、不同 locale 的会话参数正确（P1-3）；生成、导入、清除、同 URI 替换、部分写入成功后旧授权失效（P1-8）。

## 检查点 3 · 跨端接线与全调用链
**R1-W**：K2 路由判定（按 `kind` 的 `PlanFor`）；K3 peer 卸载（Offer Void 且签票前清材料，Handle 校验不消耗）；K4 各承载位置与「交付前结束则撤销」；K6 `authRequired.reason` 与借用等待恢复；golden 与 WIRE.md（K10-2/3）；`scripts/e2e/` 迁移到新契约，`selftest.sh` 通过。
**R2-W**：K2/K3 协调器接入；K4 结果消费（含 SFTP 等待 SSE 结果、删除「首字节即激活」）；K6 重试矩阵（删除 `.policyDenied` 重认证分支）；K7-6 记住密码依据；K9-7 来源分组（macOS 测试连接 / 部署公钥接入注册表，显式覆盖必须实际认证，leader 取消结束同轮等待者）；K9-9 调用方迁移与观察者解绑；能力 `conn.authOutcome`。

**通过条件**：真实 netd 下跨业务（PTY + SFTP + monitor + 转发）一次认证；peer 卸载零取材且材料不进 ticket / session / 对端（K2-5 竞态单独覆盖）；SFTP 无 Offer、借用 SFTP、SSE 重连与快照恢复、终态先到、101 后授权失败均不重放（P1-4）；HOST_SSH 有跳板与无跳板、旧编辑器、旧 SFTP、完整父链及解析失败（P0-6）；真实 QuickConnect 跨入口、人工覆盖不被 agent 替代、未采用密码零保存（P1-5）；monitor 保留消息不可由远端 / peer 注入；跨端 wire 序列集成测试（exec 帧 5、monitor 首行顺序、缺失 / 重复 / 乱序结果）；能力缺失零取材；两端对错误、激活、重试矩阵结论一致。

## 检查点 4 · 删除与验收
- 删除审计：以裸 identity 借用的入口、`OnCommit` 先于建 entry 的顺序、`targetConstraint`、`sentFactors()` 身份、Lease 带材料 `mode`、SFTP 首字节激活、`.policyDenied` 重认证、HTTP 处理器内分散的信任修订推进、R2 「`credentials:`」旧调用。结果文件列出全部删除符号。
- **P1-9**：`TestP209R1WaiterRevalidatesGrantAfterWake`、`TestP209R1RevokeAfterLeaseBeforeChannel`、`TestP209R1RealSSHDIdentityAndGrant`（真实 sshd，原卡指定命令，无跳过证明，日志 `phase-2-evidence/p2-09-r1-redo-real-sshd.log`，覆盖原身份复用、撤权、跨 ServerID 隔离）；修正 `p2_09_r1_redo_grant_more_test.go:185–203`（失去传输的 Handle 不得签票）；双实例双传输交叉借用、单条断开、跳板交叉借用用例。

## 共同要求
- **确定性**：用 barrier / 调用计数 / 完成事件 / 可控时钟替换审查列出的定时等待（`P209R2AuthorizationTests.swift:31,302`、`P209R2MacCallerTests.swift:115,152`、`P209R2TicketAndMetadataTests.swift:115`、`mesh/sshcore/forward_reconnect_test.go:304`）；新测试不得用 sleep 判定「没有发生」。
- **C.1 补测**：QuickConnect 在 netd 重启后恰好再问一次；已保存来源在 epoch 变化后于新的明确授权中重新读取并认证、后续业务零重复读取；用户取消使同轮等待者结束；无后台交互权限时进入明确的等待授权状态。并发场景**从真实生产入口发起**（不在测试里手工构造共享 source），三个业务须为**实际需要 SSH** 的业务（自动 HOST_SSH monitor / SFTP 若卸载到 peer 不进入 SSH 等待队列）。断言：提示期间授权入口 = 3、leader = 1、waiter = 2、材料读取 = 1、新认证 ticket = 1、认证尝试启动数 = 1；认证完成后成功认证数 = 1、Handle 借用 = 2、额外读取 = 0、额外认证 = 0、三业务均可用。
- **RED → GREEN**：每项先行为级 RED（不接受编译期 RED），日志放 `phase-2-evidence/p2-09-r12-rw1-*`。既有编译失败（如 MAS 测试）记为基线缺陷，修复编译后补对应行为测试；原实现已正确保护的行为记 BASELINE GREEN；新增缺陷必须有行为级 RED，不得以无法编译的新测试代替行为失败证据。
- **不打补丁**：新建统一实现 → 迁移全部调用方 → 删除旧实现。范围外问题写进检查点报告「待登记 BACKLOG」，由主代理登记。
- 每个子代理在每个检查点结束时写 `phase-2-evidence/p2-09-r12-rw1-<R1W|R2W>-cp<N>.md`：改了哪些文件、删了哪些符号、RED/GREEN 日志、未完成项。主代理按上方通过条件验收后才进入下一检查点。

## 验收（检查点 4 结束）
1. 解锁状态 `./scripts/test-all.sh --track direct` 与 `--track mas` 结论均 PASS（无标记）。
2. `scripts/e2e/selftest.sh` PASS。
3. iOS 模拟器 `App/Tests/Prototypes/run-ios-p209-r2.sh` 全部 PASS，并新增覆盖实际 `FleetConfigurationStore` / `FleetStore+Targets` / 编辑器调用链的专项。
4. 全部 Go 包 `go test -race ./...` PASS；真实 sshd 专项日志。
5. 结果文件新增「返工 1」节：逐项闭合（文件:行）、删除符号、测试与证据路径、未完成项。
6. 送 Codex 正式复审一次（限本轮差异）。
