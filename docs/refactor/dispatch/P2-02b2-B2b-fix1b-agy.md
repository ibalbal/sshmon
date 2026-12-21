## P2-02b-2 B2b · 微修 fix1b（agy，单进程）
**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** worktree `/Users/y/data/ios/sshmon-wt/p2-02b2`，在现有未提交改动上修改，只改 `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSessionTransportWriter.swift`（必要时同目录的 B2b 测试文件）。
- `TransportWriter.swift:76–84`：字面量 `admissionState.parsed.attachEpoch == 1` 表示「未绑定意图遇到首次附着」。改为具有业务含义的表达（例如在 `WriteAdmissionStamp` 或 `LocalResizeTarget` 上提供 `isFirstAttachment` 一类的命名判断，或由意图记录时的附着代次与当前代次比较得出），语义不变：未绑定意图只绑定到首个附着，跨过首个附着则丢弃。
- 验证：`swift test` 定向 `TerminalEngineConfigurationTests` 与 B1 相关定向全绿；报告追加到 `docs/refactor/phase-2-evidence/p2-02b2-B2b.md`「fix1b」节后停止。不读 `.git`、不运行 git。
