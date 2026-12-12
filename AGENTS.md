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

- 拿到任务卡后，先把卡拆成**互不改同一文件**的子任务，使用你自己的子代理 / 多 agent 能力并行执行（Codex：multi-agent；agy：后台子 agent）。主 agent 负责拆分、合并、跑总测试和写结果文件。
- 拆分规则：按包 / 目录 / 文件划分归属，每个子 agent 在结果文件中列出它改了哪些文件；两个子 agent 不得同时编辑同一文件。共享类型（契约）由主 agent 先写好，子 agent 只读。
- Claude 也会同时派发多张互不依赖的卡（同一工作区、文件集不重叠）。若发现本卡要改的文件正被另一张卡占用（见 `docs/refactor/cards/ACTIVE.md`），停下并在结果文件中说明，不要覆盖。
