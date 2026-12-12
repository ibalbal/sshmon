## 续跑说明（第 2 次续跑，2026-12-12。前两次执行都因 Codex 额度用完而中断）

你是同一张卡的续跑。前两次已经做了相当一部分，改动还在工作区里，没有提交。

1. 先读 `docs/refactor/cards/P2-02.progress.md` 和 `docs/refactor/cards/P2-02a.progress.md`，再运行 `git status --short` 和 `git diff`，清点**本卡负责的目录**中已有的改动：
   `Packages/SSHMonKit/Sources/SSHMonCore/Terminal/`（含 `TerminalOutputCoalescer.swift` 的修改）与 `Packages/SSHMonKit/Tests/SSHMonCoreTests/Terminal/`。
2. 逐个读这些改动，判断哪些已完成、哪些只做了一半。进度文件以原卡要求的 `docs/refactor/cards/P2-02.progress.md` 为准：先把 `P2-02a.progress.md` 的内容合并进去并删除 `P2-02a.progress.md`，再在开头追加一段「续跑清点（第 2 次）」，列出已完成、半成品和未开始的部分。
3. **只补完没做完的部分，不要重做，也不要推翻已有的改动**；发现已有改动有错就修正，并在 progress 中说明。
4. 工作区里还有另外两张卡的半成品（同时在续跑），不属于你负责的目录，一律不碰。
5. 其余要求、验收、硬性规则完全按下面的原卡执行。做完后按原卡写 result 文件。

---

