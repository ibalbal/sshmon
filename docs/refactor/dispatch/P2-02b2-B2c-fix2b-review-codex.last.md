**APPROVE。**
上轮 P1 已闭合。语义换代仅在非空、非合成输出首次 feed 前推进，G1 迟到 D 正常完成且只交付一次。
回归测试覆盖 G1 输出可读及 G2 首字节到达后失效（`TerminalCommandCompletionTests.swift:428–485`）。
本轮静态复审未发现新增 P0/P1。