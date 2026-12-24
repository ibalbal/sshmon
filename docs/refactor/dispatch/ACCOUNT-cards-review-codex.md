# 审卡（只读，省额度）：ACCOUNT-1、ACCOUNT-2、MAC-restore-control

背景：你上一轮审查了「切号时什么该隐藏、什么属于本机」的草案（结论「修改后采纳」）。Claude 逐条核实了你的 P0-1/P0-2/P0-3/P1-1/P1-2/P1-3，全部成立，据此写了三张卡。另有 P2-08c 实测发现：App 重启后恢复的终端都是只读。

请读：
- `.build/grok-tools/ACCOUNT-1.md`
- `.build/grok-tools/ACCOUNT-2.md`
- `.build/grok-tools/MAC-restore-control.md`

Claude 对你上一轮意见的取舍：
- P0-3 降为 P1：同一 macOS 用户属同一信任域（用户 2026-12-16 定的威胁模型），本机 B 看到 A 的会话元数据不是安全问题，是规格违反。
- P0-4（P3-04 审批转发设计）记入 P3-04 验收，不在本阶段做。
- P2（brokerNodeID 与决定目标矛盾）进 P3-00。
- 会话归属的判定规则（ACCOUNT-1 表格）与「切号终止 A 期间经 Mesh 的会话」是 Claude 定的产品取舍。

只回答：
1. 每张卡能否原样派发？阻断问题（会让实现方做出错误设计、遗漏你已发现的缺陷族、或文件范围不够做结构性修复）按 P0/P1 列出，写 文件:行。
2. 三张卡的文件范围是否互不重叠（ACCOUNT-1 与 MAC-restore-control 将并行）。
3. MAC-restore-control 的契约改动是否会让冷恢复抢走别人的控制权，或在账号切换后用旧租约拿回控制。
4. 对 Claude 的取舍有异议就说，但要给代码依据。
中文，≤60 行。不要改文件。
