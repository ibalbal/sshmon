# B2a 交付审查（只读，新会话）

worktree `/Users/y/data/ios/sshmon-wt/p2-02b2` 未提交改动 = B2a 两张子卡（agy 并行）：P 进度（卡 主仓库 `docs/refactor/cards/P2-02b2-B2a-P.md`，报告 worktree `docs/refactor/phase-2-evidence/p2-02b2-B2a-P.md`）与 S 搜索（卡 `P2-02b2-B2a-S.md`，报告 `p2-02b2-B2a-S.md`）；规格 `docs/refactor/dispatch/P2-02b2-agy.md` §4 §6 §12.1 §13 R2/R5。基线 = 分支已提交的 B1。

## Claude 已读代码发现（请核实并纳入结论）
- S·P1 补丁：`TerminalViewport.swift` 新增进程级单例 `SearchGenerationRegistry.shared`（按 sourceID 存代次水位、weak guard），为让代次在 `viewport = TerminalViewport()`（ED 3 / RIS）重置后存活；同时 Core 另存 `searchGeneration` 并 `advanceSearchGeneration` 推给 guard ——**同一代次两处 + 全局表**。应由 guard 独占代次（guard 存储属性，不随 viewport 重置），Core 向 guard 申请新代次。
- S·维护性：搜索约 880 行塞进 `TerminalViewport.swift`（现 1244 行），应拆独立文件。
- S·遗留：`TerminalSessionParserDriver.swift:33` `searchGenLock` 已无引用未删。
- P：`ActivityDetector+Signals.swift` 两处状态机调整（忙碌清过期 `.idle` 标题提示；显式移除时清 burst 累计）——判断是否为所有者内一致修正，还是为测试开的特例。
- P 报告称 TSan 被 S 在途改动阻塞未跑完。

## 请回答（中文，1 页内）
1. 上述各条是否成立、等级（P0 安全/数据错给，P1 用户可见功能失败或打补丁结构，P2 理论/维护）。
2. 对照 §4/§6 要求与 R2/R5 的其他 P0/P1：重点 原子提交与 `.superseded`、导航顺序、最小滚动、裁行/重排/备用屏失效与 `.stale`、历史只读与撤权（`canRead` 时返回 `.cleared` 是否误报）、回放副作用、穷举无 `default`、删除项 §12.1 ①–④⑦ 是否真删。
3. 是否残留补丁式写法（豁免标志、调用点修复、新旧并存、吞错、测试特例）。
结论 APPROVE / REJECT（列出返工清单，按 P 卡 / S 卡归属分开）。只读、不运行 git、只读改动片段、省额度。
