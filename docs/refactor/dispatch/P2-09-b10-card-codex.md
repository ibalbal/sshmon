你是 Codex，**只读，不改任何文件**，中文回答。任务：为契约 `docs/refactor/cards/P2-11-interface.md` **B.10 `credentialRequired` 附着态就地重新认证**起草一张可直接派发给 agy 的实施卡全文。

背景：P2-09 在 worktree `/Users/y/data/ios/sshmon-wt/p2-09`（未提交）正在执行「收尾 1」（`dispatch/P2-09-c1-agy.md`，依据你的复审 `dispatch/P2-09-r1review-codex.last.md`）；B.10 实施在收尾 1 之后、同一 worktree 进行，P2-09 合入前完成。

要求：
1. 先核对 B.10 文本是否足以实施；如有缺口（能力名登记位置、PromptKind 枚举两端、`POST /v1/conn/prompts/{id}` body 结构、`attemptId` 来源、`configVersion` 来源、平台「静默读取」在 macOS Keychain / iOS 的具体 API 约束、多附着方授权判定、SSE replay 语义），给出建议的契约补丁原文（Claude 审定后写入契约）。
2. 实施卡：Go 侧（conn / connsvc / sshcore / netd 路由与 golden）、Swift 侧（Core 客户端、macOS 与 iOS 凭据来源、App 接线）各自允许修改文件；实现步骤；RED-first 必须测试（以你复审第三节「必须测试」表为准，逐条落成测试名与断言）；golden 新增清单；验收命令（Go vet/test/race、Swift、`./scripts/test-all.sh` direct PASS、真实 sshd 夹具场景）；证据路径；≤2 子 agent（Go、Swift）文件归属。
3. 用户体验：有附着方时用户无感；需要用户输入时复用现有口令提示（不得新增弹窗类型）；无附着方显示现有「需要认证」状态。写进验收。
