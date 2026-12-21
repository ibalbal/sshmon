# AirTTY 重构期 · AI 执行代理规则

本仓库正在执行分层重构，**唯一规格是 [`docs/refactor/PLAN.md`](docs/refactor/PLAN.md)**。开始任何工作前先读它，再打开**任务总表 [`docs/refactor/TASKS.md`](docs/refactor/TASKS.md)**，按其顶部说明领取下一个任务（有任务卡的以 `docs/refactor/cards/PN-XX.md` 为准）。

## 角色与目录归属

| 代理 | 负责目录 | 不得修改 |
| --- | --- | --- |
| agy（Go / 协议侧实现，2026-12-08 起由用户在 agy 中统一调度） | `mesh/**`（conn、sshcore、netd、agent、server、cmd、worktree、diff）、`scripts/*.sh` 中 Go 相关、Go 测试与基准 | `App/**`、`Packages/**` |
| Antigravity agy（Swift / 渲染 / 页面侧） | `App/**`、`Packages/SSHMonKit/**`、`Packages/SwiftTerm/**`、`docs/refactor/design/**` | `mesh/**` |
| Claude（大脑 / 审查） | `docs/refactor/PLAN.md`、任务卡、接口定义、审查结论 | — |

每张卡做完后按 [`docs/refactor/REVIEW.md`](docs/refactor/REVIEW.md) 在 agy 中启动 Claude 审查。契约（Go 路由 / JSON 结构 / Swift protocol）只能由 Claude 的接口卡修改。

## 必须遵守

1. **只做任务卡里的事**。范围外问题写进 `docs/refactor/BACKLOG.md`，不要动手。
2. **不打补丁**：新建统一实现 → 迁移全部调用方 → 删除旧实现，三步都做完才算完成。不要留「新旧并存 + 开关」。
3. **零假按钮**：不要添加没有接通后端的 UI 动作；不要添加只修改提示文字的按钮。`scripts/check-unwired-hooks.sh` 必须通过。
4. **绝不修改系统网络配置**：禁止任何改路由表、DNS、系统代理、防火墙的代码（`route`、`networksetup -set*`、`pfctl`、`netsh … set`、`CreateIpForwardEntry`、写 `/etc/resolv.conf` 等）。TUN 绕过只能做单 socket 绑定。
5. **不上传到云端**：原型、截图、文档都放在仓库内本地文件。
6. **提交**：按「接口 / 实现 / 迁移 / 删除」分提交，提交信息写明删除了哪些符号。不要用「feat + fix review findings」成对提交掩盖未完成的工作。
7. **完成交付**：写 `docs/refactor/cards/PN-XX.result.md`，包括：做了什么、删了什么、测试命令与完整输出摘要、证据路径（截图/录屏/日志放 `docs/refactor/phase-N-evidence/`）、未完成项。没有证据的项视为未完成。

## 设计与审查纪律（Claude 必读，派发设计/审查的代理同样适用）

教训来源：P2-09（2026-12-14→16）在跨进程授权协议上连续两轮 REJECT，每轮都找到新的「撤权后迟到成功」窗口，逐窗口补检查补了一整天仍未收敛；改为「netd 管连接、App 管密钥、按需拉取、作废 = 关闭」后问题整类消失。

1. **同类问题第二次出现就停**：第二轮审查仍发现同一类缺陷（两份状态不一致、逐窗口检查遗漏）时，不再开下一轮补丁，先质疑前提并重新设计。
2. **先问状态该不该存在两份**：跨进程 / 跨层复制的状态是竞态之源；优先让一方独占状态，另一方按需请求。
3. **先确认信任边界是否真实**：同用户本机进程、同进程内组件之间不需要能力票据、防重放、容量限制等防护；没有安全收益的协议不做。
4. **作废要结构化**：优先用「键不同即不复用」「关闭所有者即全部终止」，而不是在每个异步窗口加检查。
5. **卡住时跳出来**：从产品（用户要什么行为、成熟产品怎么做）和架构（谁是天然所有者）两个角度，以「从零开始最简单正确的设计」为题重新想；新方案同样交对抗审查，区分整类消失的问题与仍需单独修的问题。
6. **先定终点线，按产品影响分级**：验收 = 用户可见行为 + 安全不变量的确定性测试 + 双轨门禁。审查 P0 只给安全 / 数据丢失 / 材料错给，P1 给用户可见功能失败，理论竞态与威胁模型外问题进 BACKLOG（P2-09 fix1 复审后用户指出「一轮又一轮修 bug 没有进度」）。
7. **审查看设计，不只看完成度**：测试全绿不等于通过；先对照规格找反例，再看是否有更简单统一的设计。返工上限的压力不是在错误前提上继续修补的理由。
8. **Claude 亲自读每份交付的代码，杜绝打补丁**（用户 2026-12-21：「要杜绝这个行为，我们要让项目越来越好」）：门禁 PASS 与审查 APPROVE 之外，逐段阅读实际 diff；为单个场景新增的条件分支 / 豁免 / 标志、在调用点而非所有者处的修复、新旧路径并存或过渡桥接、吞错（`try?`、空 catch）、为测试场景开的特例、断言补丁本身而非行为的测试，一律退回要求结构性修复。审查结论里写明文件:行。

## 测试命令

```sh
# 全量门禁（验收以此为准）：标准检查、Go vet/test/-race、SSHMonKit 与 SwiftTerm、
# 从源码构建 netd 夹具、macOS App 测试、iOS 构建、必跑真实进程用例
./scripts/test-all.sh                 # 默认 --track direct；--track mas 另跑
./scripts/test-all.sh --only go       # 开发中分步运行（结论为 PARTIAL，不算验收）
```

- 每次运行写 `.build/test-all/<时间戳>/summary.txt`；只有结论 **PASS** 才算通过。结果文件引用 summary 路径与结论。
- 不要设置 `TEST_RUNNER_AIRTTY_NETD_KILL_FIXTURE_DIR` 做验收：外部夹具会被标为 NOT-ACCEPTANCE。
- 各卡特有的 TSan、release 基准、故障注入、真机证据仍按卡片单独执行。

## 页面与交互设计（agy 必读，Codex 涉及 CLI 输出文案时也适用）

- 最高依据：Apple Human Interface Guidelines。
- 设计与审查遵循 `.claude/skills/apple-design/SKILL.md`（来自 https://github.com/dickwu/apple-design-skill）。每个页面实现前后都按其五个维度自查，Critical / High 必须为 0。
- 设计主张（「灵魂」）与页面产出流程见 PLAN.md 第 5 节：先写流程说明与 SwiftUI 原型（假数据，导出 PNG 快照到 `docs/refactor/design/<页面>/`），经 Claude 与用户审批后再接线实现。

## 并行执行（提高效率）

- **拆分由 Claude 做（用户 2026-12-21）**：执行代理不自行拆卡、不开 `/swarm` 或自带子代理。Claude 审查方案后把卡拆成**互不改同一文件**的子卡，同时启动多个 agy 进程，每个进程只执行自己那张子卡，严格按卡中方案实现。
- 拆分规则：按包 / 目录 / 文件划分归属，每张子卡在结果文件中列出改了哪些文件；两个进程不得同时编辑同一文件。共享类型（契约）先由一张子卡或 Claude 的接口卡定好，其他子卡只读。
- Claude 也会同时派发多张互不依赖的卡（同一工作区、文件集不重叠）。若发现本卡要改的文件正被另一张卡占用（见 `docs/refactor/cards/ACTIVE.md`），停下并在结果文件中说明，不要覆盖。
