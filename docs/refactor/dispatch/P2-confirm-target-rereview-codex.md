# 复审（续接上轮；只读，只报 P0 / P1，≤ 5 行）
按 Claude 的裁定（卡末「Claude 对 Codex 审查的裁定」「契约跟进」两节）：只采纳了 close(expecting:) 这一个 P0，另外两条降为 P2 进 BACKLOG，本轮不再报。
请确认：不带参数的 close() 已删除，没有其他路径能绕过身份校验；close(expecting:) 在身份变化时不发关闭帧；Mac / iOS 契约与测试替身已经和 Core 的新签名一致。另请检查有无新增的 P0 / P1。Claude 初判 APPROVE。
