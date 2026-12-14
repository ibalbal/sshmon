你是 Codex，**只读，不改任何文件**，中文回答。任务：把 **P2-02b-1b 第 ii 段（存档与冷恢复）** 定稿为可直接派给 agy 的任务卡。

背景：你在 `docs/refactor/dispatch/P2-02b1b-readiness2-codex.last.md` 第二、三节已起草第 ii 段规格与验收清单。此后第 i 段经两轮审查仍在收尾（worktree `/Users/y/data/ios/sshmon-wt/p2-02b1b`，未提交，部分进行中）：已有内部 `TerminalSessionRestoredBaseline` 与 `TerminalSessionCore` 内部初始化参数 `restoredBaseline:`、`classifyAttachTransition` 四类附着基线、`closeInternal()` 返回不可变裁定、可写代次与已解析输出代次分离、片间调度（存档可插入片间）。Claude 裁定见 `cards/P2-00-interface.md` 末尾「2b-1b-i 质询裁定」与 `dispatch/P2-02b1b-codex.md` 末尾「补定修订」，收尾卡 `dispatch/P2-02b1b-i-r2-codex.md`。

请输出：
1. 第 ii 段对第 i 段最终形态的依赖与接入点（文件 / 符号），第 i 段若还缺什么接入点，列出（将并入第 i 段收尾或第 ii 段卡首步）。
2. **完整派发卡**（中文，给 agy，可直接使用）：范围、允许 / 禁止修改的文件、确定规则（存档权限交集、写入时机与注入时钟、偏移与代次、四种动作表含关闭被拒与 `.ended` 非确认退出时不删存档、冷恢复流程含 `restoreState` 失败与 `sessionNotFound`、容量 / 淘汰 / 显示保护 / 删除后迟到写入失效、遗留临时文件清理、账号隔离）、可确定性验收清单（建议测试名，含真实 netd 链路连续两次冷恢复与 `overflow_reset` 后强退恢复）、门禁命令、结果与证据路径、执行约束（只用 Gemini 4 Neon (XHigh)、不要 monitor、≤3 子 agent、不 commit/push、遇弹窗或锁屏只记录不等待）。
3. 用户体验检查：冷恢复画面、「已建立新终端」提示、存档失败、容量放弃写入时，用户能看到什么、不该看到什么（只列规则，平台呈现留给 P2-05/06）。
