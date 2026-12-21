fix3b 已完成。门状态变化统一触发 FIFO 重新评估，第二笔输入无需等待下一次按键即可送达。

- RED 已复现，GREEN 56/56 通过
- TSan 56/56 通过，无竞争报告
- macOS App 回归 2/2 通过
- 末帧反馈测试 1/1 通过

[报告已追加 fix3b](docs/refactor/phase-2-evidence/p2-02b2-B1b.md)，按要求停止。