# 接口补充 · `TerminalSplitTree.replaceLeaf`（Claude 接口卡 + agy 实施，单进程）

**先读 `docs/refactor/cards/AGY-CODE-RULES.md`。** 来源：BACKLOG「`TerminalSplitTree` 缺原生 `replaceLeaf`」（P2-06A 复审）。在 05C / 06C 之前完成。主仓库 `/Users/y/data/ios/sshmon`。**所有测试在前台运行。** 不读 `.git`、不运行 git、不跑 test-all.sh。

## 接口（Claude 定，原样实现）
```swift
// Packages/SSHMonKit/Sources/SSHMonCore/Terminal/TerminalSplitTree.swift
/// 把叶子 `old` 换成 `new`：拓扑、split ID、比例全部保持不变；若 `old` 是焦点，焦点移到 `new`。
/// `old == new`、`old` 不在树中、`new` 已在树中 → 不改树，返回 false。
@discardableResult
public mutating func replaceLeaf(_ old: UUID, with new: UUID) -> Bool
```
实现复用现有 `Node.mapLeaves`，它天然保留 split ID 和比例，不新增遍历。

## 迁移与删除
- 删除 `App/iOS/Terminal/TerminalSplitWorkspaceView.swift` 中的 `extension TerminalSplitTree { mutating func replaceLeaf … }`。这段代码用公开 API 重建满树，会重新生成全部 split ID。
- 调用方 `App/iOS/Stores/TerminalStore.swift:178、251` 签名不变，直接改用 Core API。
- 删除后 grep 零命中：`rebuilt.split(`、`splitID(holding:`。

## 测试（SSHMonKit，新增或并入现有 SplitTree 测试文件）
1. 单叶：替换后只剩新叶，焦点为新叶。
2. 嵌套树：替换后 split ID 集合、比例、叶子顺序与替换前完全一致，只有该叶被换掉。
3. 8 叶满树：替换成功，结构同上。
4. 焦点：替换焦点叶 → 焦点移到新叶；替换非焦点叶 → 焦点不变。
5. 拒绝：`old == new`、`old` 不存在、`new` 已在树中，均返回 false，树不变。
6. 编解码往返后结构不变。

验证：`swift test --package-path Packages/SSHMonKit --filter TerminalSplitTree`；iOS 只需编译通过，命令为 `xcodebuild build`，scheme 与 destination 按 `scripts/test-all.sh` 中 iOS 构建步骤；iOS 06A 相关单测若能定向运行，就运行。结果写入 `docs/refactor/phase-2-evidence/p2-split-replaceLeaf.md` 后停止。
