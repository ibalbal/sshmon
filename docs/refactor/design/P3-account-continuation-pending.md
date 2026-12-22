# 已被取代（2026-12-22）：见 `P3-account-switching.md`。以下为 12-21 待议原文

状态：**待用户决定**。PLAN §3.4 现文本（用户 2026-12-21「一键换号 + 自动换号」）暂不改动。

## 冲突（Claude 已核实原文，2026-12-21）
- OpenAI 使用条款：禁止 "circumvent any rate limits or restrictions"；禁止共享账号凭据。
- Anthropic Claude Code 合规页：套餐额度 "assume ordinary, individual usage"；"Anthropic does not permit third-party developers to offer Claude.ai login into their own applications"；不得 "collect, store, or intermediate Claude.ai credentials or session tokens"。
- 结论：多个订阅账号之间轮换以突破额度，与用户硬约束「账号零风险」冲突；用户点确认不改变条款。

## Codex 推荐、Claude 认同的方案（讨论原文 `docs/refactor/dispatch/P3-account-switch-discuss-codex.last.md`）
1. 「自动换号」改为**自动续跑**：按用户排序只走官方允许渠道——官方额外用量（Claude usage credits 已核实支持消费上限；Codex Credits 未核实）→ 其他引擎接手 → API 按量付费（有预算）→ 都不可用则暂停，重置后自动续跑。一键模式 = 同一机制加确认卡。恢复额度后不自动换回。
2. **上下文归任务**：Go 侧 Run / Task 在工作过程中持续记录目标、用户修正、约束、已完成与证据、决策与原因、改动文件、测试结果、下一步；交接摘要是派生视图。同引擎同账号用官方原生续接提高保真度。否决：跨账号共享私有会话记录、剔除加密内容续接。
3. **副作用安全**：接手前确认旧执行已停止、核对进行中操作（部署 / 提交等）的结果，结果不明则停在该步；旧审批不转给新执行。
4. 多账号配置档保留，只用于正常身份区分（工作 / 个人、组织隔离），不用于轮换突破额度。
5. 红线：不接触凭据、只用官方 CLI 登录；不伪造客户端；不调用非公开额度接口；换供应商须事先获得项目数据外发授权与费用预算。
6. 只有确认额度耗尽才触发；429 限流、登录失效、服务故障分别处理。

## Claude 补充（推测，待 P3-00 核实）
- 24 小时无人值守 Bot 使用订阅登录可能不符合「普通个人使用」，更稳妥走 API Key。

## 明天要用户决定
- 是否把 PLAN §3.4「自动换号」改为「自动续跑」（去掉订阅账号轮换）。
- 续跑渠道默认顺序与费用默认值（未授权付费时是否默认禁止）。
- 换供应商的数据授权粒度（按项目 / 按 Workspace）。
