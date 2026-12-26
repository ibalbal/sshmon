# 审卡（只读，省额度，≤ 30 行）：TERM-observer-size

## 目标
另一台设备旁观（或之后接管）本机终端时，画面与宿主完全一致，不乱码；控制权切换时尺寸自然跟随；不引入第二份尺寸状态。

## 材料
卡：`.build/grok-tools/TERM-observer-size.md`。代码在主仓库（只读）。

## 只问
1. 根因两条（App 丢 `presence_update` 尺寸；Go `inputResize` 不广播）是否成立？还有没有别的路径会让旁观者网格与 PTY 不一致（附着初始尺寸、shared 写模式、shell 替换、冷恢复、iOS）？文件:行。
2. 「网格尺寸唯一决定点在核心配置层」的所有权划分对不对？会不会和现有 resize 合并通道、恢复期 resize 闸门（`TerminalSessionCore.resize` 的 `blocksRestoreResize`）冲突？
3. 卡的文件范围够不够做结构性修复？Mac 等比缩小绘制在现有 Metal 渲染里是否可行（给出入口），不可行时更好的产品做法是什么？
按 P0/P1/P2 分级。不要改文件，不运行 git。中文。
