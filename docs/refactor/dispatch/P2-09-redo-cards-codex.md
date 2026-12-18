你是 Codex，**只读，不改任何文件**，中文回答。依据：你的设计 `docs/refactor/dispatch/P2-09-design-codex.last.md`；主工作区已冻结契约 `docs/refactor/cards/P2-11-interface.md` 末尾「P2-09 统一认证身份修订（2026-12-14 冻结）」（含用户裁定：采用统一重做；ServerID 是隔离边界；OpenSSH 能证明的复用、不能证明的各自认证）以及 B.9、B.10.1–B.10.9。实施在现有 worktree `/Users/y/data/ios/sshmon-wt/p2-09` 上继续（当前未提交改动已另存 `docs/refactor/phase-2-evidence/p2-09-c1-baseline.patch` 作基准）。

用户担心卡片膨胀：把你拆卡方案的 D1–D11 **合并为 4 张卡**，每卡一个目标，输出可直接派发给 agy 的**全文**：
- **R1 Go 认证核心**（D1+D2+D3+D4）：AuthIdentity 唯一构造、AuthAttempt 不可逆终止（含原生 ssh-agent signer 包装）、AuthGrant 与控制面证明、SSHCore 连接池与拨号合并只按完整身份。
- **R2 Swift 授权协调与 iOS 版本事务**（D5+D6）：与 R1 文件零重叠，可由同一次 agy 运行的另一个子 agent 并行。
- **R3 Go 业务迁移 + OpenSSH 受管 master + stderr/exec 输出**（D7+D8+D9），依赖 R1。
- **R4 B.10 附着态恢复 + 删除旧路径 + 跨平台总验收**（D10+D11），依赖 R1–R3。

每张卡须含：唯一目标；开工条件；允许 / 禁止修改文件（精确到目录或文件，R1 与 R2 零重叠核验）；对当前 worktree 的**保留清单**与**必须删除 / 重写清单**（符号级：ConnectionFingerprint 的复用用途、sshReconnectIdentity、adoptedSessionIdentity、PoolOnly、recoverySessionID、resolvedFP 跟随、session_adopt.go、iOS 懒回填等）；实现步骤；RED-first 测试清单（取自你第五节风险矩阵与三轮审查遗留的全部 P0/P1，逐条映射到测试名）；golden；验收命令（Go vet/test/race、Swift、`./scripts/check-unwired-hooks.sh`、`./scripts/test-all.sh` direct PASS、真实 sshd / OpenSSH master 专项）；证据路径前缀 `p2-09-rN-*`；子 agent 文件归属（≤2/卡）。另说明 R1+R2 合并为一次 agy 运行时主 agent 的职责与门禁顺序。
约束写进每张卡：只用 Gemini 4 Neon (XHigh)，禁止切换模型；不要 monitor；不 commit、不 push；不要用读文件工具读取 `.git`；遇弹窗或锁屏只记录不等待；规格缺口写「质询」并停在该项。
